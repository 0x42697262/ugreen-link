// SPDX-License-Identifier: GPL-3.0-or-later
//! Data Link session: the app's startup sequence, GetState polling, transmit requests and
//! grants, packet receive, DpConnect / DpAlive / DpDisconnect, link status and the KM hotkey
//! re-send, as a single-threaded state machine.
//!
//! The macOS framework runs this on several threads (`ReceiveCmdProc` @0x182d5 polls,
//! `AliveProc` @0x46a0 connects and keeps alive, `ReceiveThread` dispatches, `SendCmd`
//! @0x1861e waits for the grant). Here `step(now)` does one round of the same work and returns
//! when it wants to run next; nothing blocks except the USB command itself. Time is passed in
//! (milliseconds, monotonic), so tests drive it with a virtual clock.
//!
//! Every command goes through `transport.Transport`, i.e. through the gate.

const std = @import("std");
const protocol = @import("protocol.zig");
const packet = @import("packet.zig");
const transport = @import("transport.zig");
const throttle = @import("throttle.zig");
const logging = @import("logging.zig");
const limits = @import("limits.zig");
const timing = @import("timing.zig");

/// The app's timing, in milliseconds.
pub const Timing = struct {
    /// `InitSlotCmd` @0x8b37: usleep(400 ms) before SwitchUFP(1).
    init_switch_delay: u64 = 400,
    /// `InitSlotCmd` @0x8b4d: usleep(100 ms) after it; then `InitDataTransfer` flushes.
    init_flush_delay: u64 = 100,
    /// `ReceiveCmdProc` @0x18319: usleep(100 ms) before the first GetState.
    poll_start_delay: u64 = 100,
    /// `RcvCmdInterval`: 20 ms idle (@0x18444), 10 ms busy (@0x1845a, @0x18470).
    poll_idle: u64 = 20,
    poll_busy: u64 = 10,
    /// Back to idle after this many quiet polls (@0x18439..0x18442).
    busy_polls: u32 = 10,
    /// protocol.md 6.1: 50 ms after a failed GetState.
    poll_after_failure: u64 = 50,
    /// `SendCmd` @0x18746: wait 4000 ms for the grant.
    grant_timeout: u64 = 4000,
    /// `SendCmd` @0x187de..0x187e9: at most 30 requests per transmit.
    max_send_cmds: u32 = 30,
    /// `AliveProc` @0x48b4..0x4855: usleep(100 ms) after each DpConnect attempt.
    connect_gap: u64 = 100,
    /// `AliveProc` @0x4876: Master sends DpAlive after 3 s without traffic.
    alive_idle: u64 = 3000,
    /// `AliveProc` @0x47e9: 13 s without traffic -> disconnected.
    alive_timeout: u64 = 13000,
    /// `DelaySendSwitchUFP` @0x9cd7: SwitchUFP(1) 10 s after the device re-appeared.
    reinit_switch_delay: u64 = 10000,
    /// Retry a failed INQUIRY after this long.
    inquiry_retry: u64 = 1000,
    /// INQUIRY failing this long after a device open (with the owed resets in between): the
    /// bridge does not answer; only a replug has recovered it (restart-wedge-2).
    inquiry_stuck_ms: u64 = 30_000,
    /// Largest packet we send in a stream: the peer's MaxPacketSize ([0x10] of its DpConnect)
    /// and this cap (tests lower it to exercise multi-packet streams).
    max_packet: u32 = packet.max_len,
    /// File job: wait this long between two packets of an active job stream (0: back to back,
    /// as `SendfilesProcess` does; tests use 1 ms).
    job_gap: u64 = 0,
    /// File job: a failed packet waits for the peer's 0x85 (code 0 resend, 1 skip the file, 2
    /// cancel) for `job_tries` x `job_retry` (40 s: `GlTransmitPacketEnd` @0x18ca8..0x18d61 waits up
    /// to 40 rounds of about 1 s for it), then the job ends. No resend of our own without an 0x85
    /// (user decision P1 (a), app-exact; jobpace-findings 2.2).
    job_retry: u64 = 1000,
    job_tries: u32 = 40,
    /// File job: the next packet's data is not read yet (`JobNext.not_ready`): look again after
    /// this long (the source's wake, `jobDataReady`, comes sooner). Longer than `poll_busy`, so
    /// GetState polling goes on meanwhile, as in a long FileRateLimit wait.
    job_wait_ms: u64 = 20,
    /// Mid-chain the receiver sits in its read for our announced packet; its read fails after about
    /// 5.5 s (2gb-run2). A packet not read from the disk within this ends the job with the 0x07
    /// status 2 before that (gate P3 r11 G11-S2).
    job_stall_ms: u64 = 3000,
    /// Resume gate: our job stream (re)starts only with enough data read ahead (`jobGate`), or after
    /// this long anyway: at the job's start (the 0x44 must reach the receiver within the 10 s it
    /// accepts a job after its 0x42) and at a resume (below the receiver's 15 s idle limit,
    /// `daemon.job_idle_ms`).
    job_gate_start_ms: u64 = 4_000,
    job_gate_resume_ms: u64 = 8_000,
    /// Packets one receive call reads at most. A peer stream still going on after that is read
    /// on at its announced length in the very next step, without a GetState in between, and
    /// nothing of ours is transmitted until it ends (filetest-1 wedge; jobpace-findings R1, R3).
    rx_rounds: usize = 64,
    /// Receiver pacing (R5, `GlReceiveAndWriteFile` @0x536b..0x54b3): before reading the next 0x88
    /// of the job we receive, more than this since `CommandStartTime` pauses the sender (type 5,
    /// then 0x85 code 0). The app: whole seconds > 0 (`setg`) or `cmpl $0x61a81` (>= 400001 us),
    /// i.e. more than 0.4 s. 0 = off (so is `Settings.receiver_pacing` false).
    pace_ms: u64 = 400,
    /// The same while this PC forwards the mouse and keyboard (a HID stream is attached) with
    /// `HidPiggyback` off: the receive loop follows the job's stream to the pause and type-2 reports
    /// go only between its reads, so HID waits that long (2gb-run2: 412 ms gaps). The same pause,
    /// only sooner; costs about a fifth of the throughput meanwhile. With `HidPiggyback` on every
    /// read carries a report, so the app's `pace_ms` applies (docs/files.md "How it works" item 7).
    pace_forwarding_ms: u64 = 100,
    /// S3 off: poll GetState between the packets of our own active job stream too (the behavior
    /// before S3; tests and the benchmark compare both). The app does not (`GlTransmitPacket`
    /// @0x18a7c pauses polling while its stream is active).
    poll_during_own_stream: bool = false,
};

/// Local settings (ini keys).
pub const Settings = struct {
    /// BoundaryMode: 0 Left, 1 Right, 2 Top, 3 Down.
    arrangement: u32 = 0,
    /// ClipboardMode.
    clipboard: bool = true,
    /// KmKey; null = index 8 ("none": GlSetKmKey sends nothing).
    km_key: ?protocol.KmKey = .L_SHIFT,
    /// `[ugreen-link] AllowExtendedKmKeys`.
    extended_km_keys: bool = false,
    /// `[ugreen-link] KeyRollover`: keys per keyboard report (1 or 6), for the gate.
    key_rollover: u8 = 1,
    /// Mouse crossing is enabled: after every device open, send all keys and buttons up to the
    /// other PC first (covers a daemon that died while a key was held there).
    hid_all_up_on_open: bool = false,
    /// Gap between the reports of a mouse stream (`MouseReportMs`); batches and Ctrl+Alt+Delete
    /// keep `hid_gap_ms`.
    stream_gap_ms: u64 = hid_gap_ms,
    /// Type Ctrl+Alt+Delete when the peer sends 0x52 (`AllowPeerCtrlAltDel`; the app always does).
    allow_peer_cad: bool = false,
    /// Pause the sender of a job we receive about every 0.4 s, as the app does (`ReceiverPacing`,
    /// user decision R5 (a); `Timing.pace_ms`).
    receiver_pacing: bool = true,
    /// `FileRateLimit` in MB (10^6 bytes) per second, 0 = unlimited: our job's 0x88 data waits for
    /// the token bucket before it goes out (whole packets, never split), and the job we receive is
    /// paused (R5: type 5, then 0x85 code 0 once the bucket has refilled) when its data runs ahead.
    /// The receive side needs `receiver_pacing`. The daemon's default is 50; 0 here (tests).
    file_rate_mbps: u32 = 0,
    /// `HidPiggyback`: a report of the mouse-crossing stream rides in the CDB of the next type 0, 1
    /// or 4 command that goes out at its slot, as the app does (`GlIssueScsiCommand` @0x8d22;
    /// protocol.md 3.4); else it goes as type 2. Off: type 2 only.
    hid_piggyback: bool = true,
};

/// `GlGetHbConnectionStatus` @0x16664.
pub const LinkStatus = enum {
    disconnected,
    connected,
    force_connected,
    mismatch,

    pub fn name(self: LinkStatus) []const u8 {
        return switch (self) {
            .disconnected => "Disconnected",
            .connected => "Connected",
            .force_connected => "ForceConnected",
            .mismatch => "MisMatch",
        };
    }

    /// The status whose `name` is `text` (`status`: `link.status`), or null.
    pub fn parse(text: []const u8) ?LinkStatus {
        for (std.enums.values(LinkStatus)) |s| if (std.mem.eql(u8, text, s.name())) return s;
        return null;
    }
};

pub const Counters = struct {
    get_state: u64 = 0,
    /// Commands not sent because the transport owes a Reset Recovery (G6-T1).
    recovery_waits: u64 = 0,
    /// Owed resets that ran, and how many of them early for a key release (G7-T2).
    owed_resets: u64 = 0,
    early_resets: u64 = 0,
    /// SendCmds tried again after a failed CSW (ours, not app-evidenced; G6-W1).
    send_cmd_retries: u64 = 0,
    /// Bulk-Only Reset Recoveries the transport sent (logged as they happen).
    bot_resets: u64 = 0,
    send_cmds: u64 = 0,
    grants: u64 = 0,
    /// Transmit requests that got no grant within 4 s.
    timeouts: u64 = 0,
    packets_out: u64 = 0,
    packets_in: u64 = 0,
    /// Received packets dropped (not a link packet, or not linked).
    dropped: u64 = 0,
    flushes: u64 = 0,
    /// USB command errors other than a lost device.
    errors: u64 = 0,
    /// Commands the allowlist refused (a bug if it ever happens).
    refused: u64 = 0,
    km_keys: u64 = 0,
    switches: u64 = 0,
    device_opens: u64 = 0,
    /// Reports sent from the mouse-crossing stream as type 2.
    hid_stream: u64 = 0,
    /// Reports of the stream that rode in a type 0, 1 or 4 CDB (`HidPiggyback`) whose command passed,
    /// and those whose command failed (each counted as maybe held; a key or button state is sent again).
    hid_piggyback: u64 = 0,
    hid_piggyback_failed: u64 = 0,
    /// 0x50 MouseCross sent / received.
    cross_out: u64 = 0,
    cross_in: u64 = 0,
    /// 0x53 sent / received, 0x85 acks sent / received.
    /// Clipboard streams sent / received (headers).
    clip_out: u64 = 0,
    clip_in: u64 = 0,
    orien_out: u64 = 0,
    orien_in: u64 = 0,
    /// Received 0x52 CtrlAltDel packets (typed to the peer through the bridge keyboard).
    cad_in: u64 = 0,
    acks_out: u64 = 0,
    acks_in: u64 = 0,
    /// File jobs: packets sent / received, jobs started / accepted / refused.
    job_packets_out: u64 = 0,
    job_packets_in: u64 = 0,
    jobs_out: u64 = 0,
    jobs_in: u64 = 0,
    jobs_refused: u64 = 0,
    paste_out: u64 = 0,
    paste_in: u64 = 0,
    /// Job packets sent again after the peer's 0x85 code 0 (the backup, then the failed one).
    job_resends: u64 = 0,
    /// Received job packets dropped as duplicates ((int8)(TxSeq - expected) < 0: the sender's
    /// backup resent, `ReceiveData` @0x1922f..0x1924c).
    job_dups: u64 = 0,
    /// Bulk-Only Reset Recoveries the transport did not send (rate limit, or the last one failed).
    resets_skipped: u64 = 0,
    /// Steps that read on in a peer stream left after `rx_rounds` (no GetState in between).
    chain_resumes: u64 = 0,
    /// Receiver pacing (R5): pauses (a type 5 ended the job's stream before its next 0x88) and the
    /// 0x85 code 0 resumes sent after them.
    pauses: u64 = 0,
    code0_sent: u64 = 0,
    /// FileRateLimit: pauses of the received job because its data ran ahead of the bucket (also
    /// counted in `pauses`), and our job packets held back for the bucket.
    rate_pauses: u64 = 0,
    rate_waits: u64 = 0,
    /// Pauses of the received job because the writer's ring was full (also counted in `pauses`).
    backlog_pauses: u64 = 0,
    /// S3: polls left out while our job stream went out back to back.
    polls_skipped: u64 = 0,
    /// Steps where a transmit of something else (0x50, acks, clipboard, ...) waited because our
    /// job stream was mid-chain.
    deferred_mid_chain: u64 = 0,
    /// Jobs ended because the disk did not deliver a packet mid-chain within `job_stall_ms`.
    job_stalls: u64 = 0,
    /// Times our next job packet's data was not read yet (the reader thread is behind the disk).
    job_data_waits: u64 = 0,
    /// Resume gate: starts of our job stream held until enough data was read ahead, and those that
    /// went after the gate's time limit anyway.
    gate_waits: u64 = 0,
    gate_timeouts: u64 = 0,
};

pub const Peer = struct {
    clipboard: bool,
    arrangement_byte: u8,
    connect_type: u8,
    max_transfer: u32,
};

pub const Event = union(enum) {
    device_opened: struct { role: ?protocol.Role },
    device_lost,
    link: struct { status: LinkStatus, code: u8 },
    leds: u3,
    switch_sent,
    km_key_sent: protocol.KmKey,
    /// The peer's 0x50 MouseCross: the cursor comes to this PC (only while linked).
    mouse_cross: packet.CrossInfo,
    /// The peer's 0x53 ChgOrien: its arrangement (mirrored here) and clipboard setting.
    chg_orien: struct { arrangement: u32, clipboard: bool },
    /// The peer's 0x52 CtrlAltDel: Ctrl+Alt+Delete is being typed to it through the bridge.
    ctrl_alt_del,
    /// The peer has files on its clipboard (0x41 format 1, `CopyFileUrlToPasteboard` @0x79b4).
    files_offered,
    /// The peer pastes: it asks for the files we offer (0x42, `ReceiveDpPasteFiles` @0x17ada).
    paste_requested,
    /// A file job ended (sent or received; `error` null = complete).
    job_end: struct { incoming: bool, err: ?anyerror },
};

pub const Logger = struct {
    ctx: ?*anyopaque = null,
    func: logging.Fn,
};

pub const TxKind = enum {
    connect,
    alive,
    disconnect,
    mouse_cross,
    chg_orien,
    ack,
    clipboard,
    /// 0x41 format 1, 0x42, a packet of our file job, 0x85 code 2 for a job we receive.
    clip_files,
    paste_files,
    job,
    job_cancel,
    /// 0x85 code 0 after our pause of the job we receive (R5).
    job_resume,

    pub fn ty(self: TxKind) packet.Type {
        return switch (self) {
            .clip_files => .clipboard,
            .paste_files => .paste_files,
            .job => .send_files,
            .job_cancel, .job_resume => .response,
            .connect => .dp_connect,
            .alive => .dp_alive,
            .disconnect => .dp_disconnect,
            .mouse_cross => .mouse_cross,
            .chg_orien => .chg_orien,
            .ack => .response,
            .clipboard => .clipboard,
        };
    }
};

/// TxSeq after `s`: 1..255, 0 skipped (`BackupPacketAndIncreaseTxSeqByStreamId` @0x573e,
/// `UpdateRxSeqByStreamId` @0x585e).
pub fn nextSeq(s: u8) u8 {
    return if (s == std.math.maxInt(u8)) 1 else s + 1;
}

/// Backup resends after an 0x85 code 0 (`GlTransmitPacketEnd` @0x18dc3..0x18dde: 3 tries), and
/// transmits of one job packet before the job ends (`TransmitDataWithResp` @0x16dc5: 3 rounds).
pub const backup_tries: u8 = 3;
pub const job_rounds: u8 = 3;

pub const Tx = struct {
    kind: TxKind,
    deadline: u64,
    send_cmds: u32,
    /// SendCmd answered CommandFailed: try it again at this time (filetest-1 bug 3). NOT
    /// app-evidenced: the retry loop of `GlIssueScsiCommand` @0x8da4..0x8dd2 tests
    /// `GetLastError() == 2`, which is never set (gate P3 r6 G6-W1); the nearest app behavior is
    /// SendCmd's re-issue when woken without a grant (@0x187c7..0x187e9).
    retry_cmd_at: ?u64 = null,
    cmd_fails: u8 = 0,
};

/// End-of-stream acks waiting to be sent.
pub const max_acks = 8;
/// Events queued for the daemon.
pub const max_events = 64;
/// The end of the FileInfo size field.
const file_size_end = packet.file_info_size_offset + @sizeOf(u64);

/// SendCmd tries for one transmit request before it counts as failed, and the pause between.
pub const send_cmd_tries: u8 = 3;
pub const send_cmd_retry_ms: u64 = 100;
/// Try a held HID report again this long after the transport said a reset is owed.
pub const recovery_retry_ms: u64 = 100;
/// How long a queued 0x42 waits for the link to come back.
pub const paste_relink_ms: u64 = 6000;

pub const Phase = enum {
    /// No device.
    idle,
    /// Device attached, INQUIRY next.
    inquiry,
    /// First start: SwitchUFP(1) at `deadline` (InitSlotCmd).
    init_switch,
    /// First start: FlushCmdReq at `deadline` (InitDataTransfer).
    init_flush,
    running,
};

pub const RequestState = enum { idle, pending, sent, failed };

/// Gap between HID reports: 10 ms, never faster than the app. `HidCmdProc` drains its queue with
/// `RunHidCmd` @0x17e20 then usleep(1000) @0x17dfe, and `IssueHidCmd` itself waits up to 10 ms
/// for a GetState piggyback (@0x8eb0) before sending type 2: about 1..11 ms per report. The
/// usleep(10000) @0x17df4 runs only after a release-all (@0x17dba); `ReceiveCtrlAltDel` sleeps
/// 10 ms between its reports (@0x17c20). ugreen-link piggybacks only the crossing stream's reports
/// (`Settings.hid_piggyback`, docs/safety.md "HID piggyback on types 0, 1 and 4").
pub const hid_gap_ms: u64 = 10;

/// What `ReceiveCtrlAltDel` @0x17bde types to the peer through the bridge keyboard, 10 ms apart,
/// in the shape our HID rule allows: Ctrl, + Alt, + Delete, Delete up, all up. The app's own
/// reports put Ctrl and Alt also in the key slot (`02 01 E0`, `02 05 E2`; the bridge ignores
/// E0..E7 in a slot) and its fifth report types Ctrl+Alt+A (`02 05 04`, @0x17c81, a slip): both
/// left out.
/// At most one Ctrl+Alt+Delete sequence per this many ms (a peer cannot hammer it).
pub const cad_gap_ms: u64 = 2000;

const cad_ctrl = protocol.hid_mod_left_ctrl;
const cad_ctrl_alt = protocol.hid_mod_left_ctrl | protocol.hid_mod_left_alt;
pub const cad_reports = [_]protocol.HidReport{
    protocol.keyReport(cad_ctrl, 0),
    protocol.keyReport(cad_ctrl_alt, 0),
    protocol.keyReport(cad_ctrl_alt, protocol.hid_usage_delete),
    protocol.keyReport(cad_ctrl_alt, 0),
    protocol.keyReport(0, 0),
};

/// Where received clipboard streams go (`ReceiveDpClipboard` @0x17844): the header, then the
/// data of each 0x88 packet of the same StreamId. Called synchronously while receiving; the
/// bytes are only valid during the call.
pub const ClipSink = struct {
    ctx: *anyopaque,
    begin: *const fn (ctx: *anyopaque, stream: u32, format: u8, total: u64) void,
    data: *const fn (ctx: *anyopaque, stream: u32, bytes: []const u8, last: bool) void,
};

/// What `JobSource.next` built: the packet, nothing yet (its data is not read yet; ask again later
/// with the same TxSeq), or the end of the job.
pub const JobNext = union(enum) { pkt: []u8, not_ready, over };

/// The sending side of a file job (`files.Sender`): the session numbers and transmits.
pub const JobSource = struct {
    ctx: *anyopaque,
    /// Build the next packet into `buf` with this StreamId and TxSeq. Never waits for the disk.
    next: *const fn (ctx: *anyopaque, buf: []u8, stream: u32, seq: u8) JobNext,
    /// Build the previous packet again. Not called any more: a packet not taken stays built in
    /// `job_buf` until it goes out, and the last one that went out is kept in `job_backup` (S2).
    again: *const fn (ctx: *anyopaque, buf: []u8) ?[]u8,
    /// The peer skips the current file (0x85 code 1).
    skip: *const fn (ctx: *anyopaque) void,
    /// We cancel: the next packet is the canceled last one.
    cancel: *const fn (ctx: *anyopaque) void,
    /// The packets after the pending one can be built without waiting for the disk: they carry at
    /// least `bytes` of data, or reach the end of the job, or the source cannot read further ahead.
    /// Null: always (a source that never waits).
    ready: ?*const fn (ctx: *anyopaque, bytes: u64) bool = null,
    /// The disk did not deliver in time mid-chain: the next packet is the 0x07 with status 2 (the
    /// app's shape for a file that shrank after its length was announced, @0x15ee4). Null: a source
    /// that never waits.
    give_up: ?*const fn (ctx: *anyopaque) void = null,
};

/// The receiving side of a file job (`files.Receiver` behind the daemon).
pub const JobSink = struct {
    ctx: *anyopaque,
    /// A 0x44 arrived: true to accept the job (a paste of ours is waiting for it).
    begin: *const fn (ctx: *anyopaque, stream: u32, pkt: []const u8) bool,
    /// A packet of the accepted job (0x87, 0x86, 0x88, 0x07). `pkt` is valid during the call.
    packet: *const fn (ctx: *anyopaque, stream: u32, pkt: []const u8) void,
    /// The writer's ring (R5): `.full` pauses the sender before the job's next 0x88, `.draining`
    /// holds the pause's 0x85 code 0. Null: no ring (the packets are written in the call).
    backlog: ?*const fn (ctx: *anyopaque, b: Backlog) bool = null,
};

/// What `JobSink.backlog` is asked: too full for the next 0x88, or not yet half free again.
pub const Backlog = enum { full, draining };

/// A cancel of a received job waiting to go out (`Session.cancels`); `aborted`: its type 5 went out
/// already (it ended the stream we were reading, or the stream was paused).
pub const HeldCancel = struct { stream: u32, aborted: bool = false };

/// Our file job on the wire.
pub const JobOut = struct {
    src: JobSource,
    /// The job's StreamId (assigned with the 0x44), 0 before.
    stream: u32 = 0,
    /// TxSeq of the next new packet (1, 2, .. 255, 1, ..; @0x573e).
    seq: u8 = 1,
    /// A built packet not sent yet (a slice of `job_buf`).
    pending: ?[]u8 = null,
    /// The stream is active: the next packet goes without SendCmd (@0x189cb).
    active: bool = false,
    /// The pending packet's transmit failed: we wait for the peer's 0x85 since then (S1).
    paused_since: ?u64 = null,
    /// Failed transmits of the pending packet (`TransmitDataWithResp` @0x16dc5: 3 rounds).
    fails: u8 = 0,
    /// Backup resend tries left (an 0x85 code 0 asked for it; 0 = none going on).
    resend_backup: u8 = 0,
    /// The last packet whose transmit succeeded (`BackupPacketAndIncreaseTxSeqByStreamId`
    /// @0x573e), in `job_backup`: its length (0 = none yet). It carries its own TxSeq.
    backup_len: usize = 0,
    /// The source had the next packet not ready: `jobDataReady` brings the next try forward.
    waiting: bool = false,
    /// Mid-chain and not ready since this time (`job_stall_ms`), and whether the job gave up.
    stalled_since: ?u64 = null,
    gave_up: bool = false,
    /// The resume gate holds the stream's start since then (`jobGate`).
    gate_since: ?u64 = null,
};

/// A stream of HID reports (mouse crossing): the session pulls one report per slot, after any
/// batch request. The session owns the release guarantee: when the stream ends on its side (send
/// error, device lost, stop) it calls `ended` and sends the releases for what the wire holds.
pub const HidSource = struct {
    ctx: *anyopaque,
    /// The next report, or null when nothing waits.
    next: *const fn (ctx: *anyopaque) ?protocol.HidReport,
    /// Something waits (the session wakes for the next slot).
    pending: *const fn (ctx: *anyopaque) bool,
    /// The session stopped pulling (send error, device lost, stop). The owner ends the capture.
    ended: *const fn (ctx: *anyopaque, why: anyerror) void,
};

pub fn Session(comptime Bus: type) type {
    return struct {
        const Self = @This();
        pub const T = transport.Transport(Bus);

        t: ?*T = null,
        timing: Timing = .{},
        settings: Settings,
        logger: ?Logger = null,
        /// Receive buffer, at least 0x800 bytes; 0x80000 to follow streams in full.
        rx_buf: []u8,

        // ---- device --------------------------------------------------------------------
        phase: Phase = .idle,
        deadline: u64 = 0,
        /// The first device open runs the full startup; later ones the re-appear path.
        started_once: bool = false,
        /// Set when a command reported the device gone; the owner closes and detaches.
        lost: bool = false,
        /// The device failed the INQUIRY check (`checkFwContent` @0xa299). The app closes such a
        /// device and never uses it (`createInterface` @0xa123..0xa151 returns 0); so do we: no
        /// command after the INQUIRY. Status stays MisMatch (0x10) until another device
        /// instance (a re-enumeration) is opened and passes.
        rejected: bool = false,
        /// INQUIRY has failed since this time (null: answered, or not tried yet).
        inquiry_failing_since: ?u64 = null,
        /// The bridge has not answered INQUIRY for `inquiry_stuck_ms` since the open (logged once).
        unresponsive: bool = false,
        /// Set with `rejected`: the owner must release interface 0 (re-attaching usb-storage),
        /// call `detach`, and not reopen the same device instance.
        release: bool = false,
        inquiry_buf: [protocol.vendor_inquiry_len]u8 = [_]u8{0} ** protocol.vendor_inquiry_len,
        inquiry_len: usize = 0,
        role: ?protocol.Role = null,
        /// `ConnectError`: bit0 INQUIRY check failed, bit1 peer DpConnect version mismatch.
        connect_error: u8 = 0,
        reinit_switch_at: ?u64 = null,

        // ---- polling -------------------------------------------------------------------
        next_poll: u64 = 0,
        poll_interval: u64 = 20,
        quiet_polls: u32 = 0,
        last_state: ?u8 = null,
        leds: u3 = 0,
        grant: bool = false,
        /// HID report `00 01 00..` queued after a DpConnect: rides on the next GetState.
        hid_pending: bool = false,

        // ---- link ----------------------------------------------------------------------
        connected: bool = false,
        alive_time: u64 = 0,
        tx: ?Tx = null,
        last_tx_end: u64 = 0,
        answer_connect: bool = false,
        answer_disconnect: bool = false,
        stream_ids: packet.StreamIds = .{},
        peer: ?Peer = null,
        /// Effective arrangement / clipboard after the peer's DpConnect (the app keeps them in
        /// memory; the ini is not rewritten).
        arrangement: u32 = 0,
        clipboard: bool = true,

        // ---- status / hotkey (app `checkStatus` + `SetKmkey`) ---------------------------
        status_seen: u8 = 0,
        km_last: u8 = 0,
        km_enable_last: bool = false,
        /// `hotkey set KEY --extended`: allow this key for the rest of the session.
        km_extended_override: bool = false,

        // ---- requests ------------------------------------------------------------------
        switch_req: RequestState = .idle,
        switch_err: ?anyerror = null,
        km_req: RequestState = .idle,
        km_req_key: protocol.KmKey = .L_SHIFT,
        km_req_extended: bool = false,
        km_err: ?anyerror = null,
        /// `debug hid`: reports sent one per type-2 command, `hid_gap` apart.
        hid_queue: [protocol.max_request_reports]protocol.HidReport = undefined,
        hid_len: usize = 0,
        hid_pos: usize = 0,
        hid_next_at: u64 = 0,
        hid_req: RequestState = .idle,
        /// The pending batch is a `--multi-key` one.
        hid_req_multi: bool = false,
        /// A queued 0x42 waits for the link until then.
        paste_relink_until: ?u64 = null,
        /// The wait for an owed Reset Recovery has been logged.
        recovery_wait_logged: bool = false,
        /// Next report of a Ctrl+Alt+Delete sequence (0x52), or null.
        cad_pos: ?usize = null,
        /// When the last sequence started (one per `cad_gap_ms`).
        cad_last: ?u64 = null,
        cad_log_at: ?u64 = null,
        hid_err: ?anyerror = null,
        /// Keys / buttons held on the other PC by reports already sent (survives a device loss:
        /// the releases go out first after the reopen).
        hid_held: protocol.HidHeld = .{},
        /// The queue was replaced by releases (stop, send error, reopen); `hid_abort_err` is
        /// the request's result once they are out.
        hid_aborting: bool = false,
        hid_abort_err: ?anyerror = null,
        hid_retried: bool = false,
        /// Mouse crossing: reports pulled one per slot when no batch is pending.
        stream: ?HidSource = null,
        /// A report of the stream to offer again before the next one (`HidPiggyback`): one whose CBW
        /// never went out, or the state copy of one whose command failed.
        stream_carry: ?protocol.HidReport = null,
        /// When the report riding on the command now running was taken, and the slot it was due at.
        piggy_taken_at: u64 = 0,
        piggy_due: u64 = 0,
        /// The `now` of the step running (for the piggyback hook, which the transport calls).
        step_now: u64 = 0,
        /// Mouse crossing: a 0x50 to send (`SendDpMouseCross` @0x17372).
        cross_req: RequestState = .idle,
        cross_x: u16 = 0,
        cross_y: u16 = 0,
        cross_err: ?anyerror = null,
        cross_canceled: bool = false,
        /// Clipboard text to send (format 7, UTF-16LE + NUL; owned by the caller until
        /// `clip_req` is no longer pending) and where to build data packets (`clip_buf`, 0x80000).
        clip_req: RequestState = .idle,
        clip_data: []const u8 = &.{},
        clip_format: u8 = packet.clip_format_text,
        /// The data packets of the clipboard stream still going out.
        clip_send: ?struct { stream: u32, pos: usize = 0, seq: u8 = 2 } = null,
        clip_next_at: u64 = 0,
        clip_err: ?anyerror = null,
        clip_buf: ?[]u8 = null,
        clip_sink: ?ClipSink = null,
        /// File jobs (phase 3c). `job_buf`: where our packets are built (the caller's, 0x80000).
        job_buf: ?[]u8 = null,
        /// A copy of the last job packet that went out (the caller's, as large as `job_buf`): resent
        /// first after an 0x85 code 0. Null: no backup resends.
        job_backup: ?[]u8 = null,
        /// Wall time for stamps taken after a long synchronous read loop (null: the step's `now`).
        clock: ?transport.Clock = null,
        job_req: RequestState = .idle,
        job_err: ?anyerror = null,
        job_out: ?JobOut = null,
        job_next_at: u64 = 0,
        job_sink: ?JobSink = null,
        /// The job stream we receive, and the last two we refused or canceled (their packets are
        /// dropped).
        job_in: ?u32 = null,
        job_refused: [2]?u32 = .{ null, null },
        /// The TxSeq expected next on `job_in` (R4; `GetRxSeqNumByStreamId` @0x5838: from 1).
        job_rx_seq: u8 = 1,
        /// Cancels of received jobs (type 5 abort, then 0x85 code 2 to the stream), the older first.
        /// Two can wait: a refused stream's, held while a paused job's code 0 is owed, and then the
        /// paused job's own (gate P3 r9 G9-P2).
        cancels: [2]HeldCancel = undefined,
        n_cancels: usize = 0,
        /// Receiver pacing (R5). `s_tvCommandStart` (@0x11108): set on every command packet
        /// received (@0x1940b) and, while null, on the first 0x86..0x88 delivered (@0x19582); null
        /// after a pause (`ClearCmmandStartTime` @0x54ae).
        pace_start: ?u64 = null,
        /// Data bytes of the current file of `job_in` still to come: while > 0 the job's next packet
        /// is a 0x88, the only read the app's pacing check runs before (@0x536b).
        job_file_left: u64 = 0,
        /// We paused this job stream (our type 5 passed): its 0x85 code 0 goes out next
        /// (`SetPausedStreamId` @0x54ae, sent by `ReceiveFileData` @0x4cbe).
        pace_resume: ?u32 = null,
        /// FileRateLimit buckets: our job's data (`tx_bucket`) and the data of the job we receive
        /// (`rx_bucket`); reset (full) at each job start.
        tx_bucket: throttle.TokenBucket = .{},
        rx_bucket: throttle.TokenBucket = .{},
        /// The paused job's 0x85 code 0 waits for the receive bucket until then (FileRateLimit).
        pace_resume_at: ?u64 = null,
        /// The payload of the paused job's next 0x88 (the code 0 waits until the bucket holds it).
        pace_need: u64 = 0,
        paste_req: RequestState = .idle,
        paste_err: ?anyerror = null,
        announce_req: RequestState = .idle,
        announce_err: ?anyerror = null,
        /// A peer stream is mid-way (the last packet read had [0x04] != 0 and no last flag) and
        /// `receive` left it after `rx_rounds`: the length of its next packet, read first in the
        /// next step. Null otherwise: every new read starts at 0x800 (@0x18fd0), also after a failed
        /// one (R2).
        rx_chain: ?u32 = null,
        /// StreamId of the packet that announced `rx_chain`.
        rx_chain_stream: u32 = 0,
        /// Data arrived during the chain (`SetDataReceived`): a waiting transmit is woken at its end.
        chain_got: bool = false,
        /// A 0x53 ChgOrien to send (local arrangement / clipboard change while linked).
        orien_pending: bool = false,
        /// End-of-stream acks (0x85 code 4) to send, by the StreamId they answer.
        acks: [max_acks]u32 = undefined,
        n_acks: usize = 0,
        stopping: bool = false,
        stop_done: bool = false,

        counters: Counters = .{},
        events: [max_events]Event = undefined,
        ev_head: usize = 0,
        ev_len: usize = 0,

        pub fn init(settings: Settings, rx_buf: []u8) Self {
            std.debug.assert(rx_buf.len >= packet.min_len);
            return .{ .settings = settings, .rx_buf = rx_buf, .arrangement = settings.arrangement, .clipboard = settings.clipboard };
        }

        // ---- public API ----------------------------------------------------------------

        /// A device was opened (first start or re-appearance after a switch).
        pub fn attach(self: *Self, t: *T, now: u64) void {
            self.t = t;
            t.policy = self.policy();
            t.piggy = .{ .ctx = self, .take = piggyTake, .done = piggyDone };
            self.lost = false;
            self.rejected = false;
            self.release = false;
            self.phase = .inquiry;
            self.deadline = now;
            self.inquiry_failing_since = null;
            self.unresponsive = false;
            self.counters.device_opens += 1;
            self.resetLink();
        }

        /// The device is gone (or closed). The link state is reset: both sides handshake again.
        pub fn detach(self: *Self) void {
            self.t = null;
            self.lost = false;
            self.release = false;
            self.phase = .idle;
            self.role = null;
            // A rejected device's INQUIRY stays visible in `status`.
            if (!self.rejected) self.inquiry_len = 0;
            self.reinit_switch_at = null;
            self.resetLink();
            // A job does not outlive its device (gate P3 r3 G3-F1): end it now, nothing of it goes out
            // on the next link.
            self.clearCancel();
            self.clearPace();
            self.job_refused = .{ null, null };
            if (self.job_in != null) {
                self.job_in = null;
                self.push(.{ .job_end = .{ .incoming = true, .err = error.DeviceLost } });
            }
            if (self.job_out != null) self.finishJob(error.DeviceLost);
            if (self.switch_req == .pending) self.finishSwitch(error.DeviceLost);
            if (self.km_req == .pending) self.finishKm(error.DeviceLost);
            if (self.cross_req == .pending) self.finishCross(error.DeviceLost);
            self.clip_send = null;
            if (self.clip_req == .pending) self.finishClip(error.DeviceLost);
            self.endStream(error.DeviceLost);
            if (self.hid_req == .pending) self.finishHid(error.DeviceLost);
            self.cad_pos = null;
            if (self.stopping) self.stop_done = true;
            self.push(.device_lost);
            self.checkStatus();
        }

        /// The link is gone: nothing queued for the old link may go out on a new one (gate G1).
        fn linkDown(self: *Self) void {
            self.connected = false;
            self.disarmResume();
            self.n_acks = 0;
            self.orien_pending = false;
            self.rx_chain = null;
            self.chain_got = false;
            self.clearCancel();
            self.clearPace();
            self.job_refused = .{ null, null };
            if (self.job_in != null) {
                self.job_in = null;
                self.push(.{ .job_end = .{ .incoming = true, .err = error.NotLinked } });
            }
            if (self.job_out != null) self.finishJob(error.NotLinked);
        }

        fn resetLink(self: *Self) void {
            self.connected = false;
            self.rx_chain = null;
            self.chain_got = false;
            self.tx = null;
            self.grant = false;
            self.hid_pending = false;
            self.answer_connect = false;
            self.answer_disconnect = false;
            self.orien_pending = false;
            self.n_acks = 0;
            self.peer = null;
            self.last_state = null;
            self.quiet_polls = 0;
            self.poll_interval = self.timing.poll_idle;
            self.arrangement = self.settings.arrangement;
            self.clipboard = self.settings.clipboard;
        }

        pub fn hasDevice(self: *const Self) bool {
            return self.t != null;
        }

        /// `GlGetHbConnectionStatus` @0x16664.
        pub fn linkCode(self: *const Self) protocol.LinkCode {
            if (self.rejected) return .mismatch_device;
            if (self.t == null or self.phase == .idle) return .disconnected;
            if (self.connect_error & protocol.connect_error_device != 0) return .mismatch_device;
            if (self.connect_error != 0) return .mismatch_peer;
            const master = self.role == .master;
            if (self.connected) return if (master) .connected_master else .connected_slave;
            // `s_cfg+0xC` (ForceConnected enable) is always 1 in the macOS app.
            if (master) return .force_connected;
            return .disconnected;
        }

        /// `linkCode` as its number.
        pub fn statusCode(self: *const Self) u8 {
            return self.linkCode().int();
        }

        /// We paused the job we receive (its 0x85 code 0 is still owed): the sender waits for us.
        pub fn pausedIncoming(self: *const Self) bool {
            const s = self.pace_resume orelse return false;
            return self.job_in == s;
        }

        pub fn status(self: *const Self) LinkStatus {
            return switch (self.linkCode()) {
                .connected_slave, .connected_master => .connected,
                .force_connected => .force_connected,
                .mismatch_device, .mismatch_peer => .mismatch,
                .disconnected => .disconnected,
            };
        }

        pub fn inquiryData(self: *const Self) []const u8 {
            return self.inquiry_buf[0..self.inquiry_len];
        }

        /// "Invoke Port-Switching": SwitchUFP(0x80) as soon as no transmit holds the device
        /// (`GlSwitchUFP` waits for `OwnershipGrantedEvent`, @0x197ed).
        pub fn requestSwitch(self: *Self) error{NoDevice}!void {
            if (self.t == null) return error.NoDevice;
            self.switch_req = .pending;
            self.switch_err = null;
        }

        /// `hotkey set`: send SwitchKmKey now (the app sends on combo change) and keep it.
        /// `debug hid`: send these reports through IssueHidCmd (type 2), in order, 10 ms apart.
        /// Not bound to the link: the app's ForceConnected crossing sends them without one.
        /// `requestHid` for a `debug hid key --multi-key` batch: its reports may hold up to 6 keys
        /// (the gate's `key_rollover` is raised for this batch only).
        pub fn requestHidMulti(self: *Self, reports: []const protocol.HidReport) error{ NoDevice, Busy, TooManyReports }!void {
            try self.requestHid(reports);
            self.hid_req_multi = true;
        }

        pub fn requestHid(self: *Self, reports: []const protocol.HidReport) error{ NoDevice, Busy, TooManyReports }!void {
            if (self.t == null or self.phase == .idle) return error.NoDevice;
            if (self.hid_req == .pending) return error.Busy;
            // Not inside a Ctrl+Alt+Delete sequence (gate P3 r2 D2-3).
            if (self.cad_pos != null) return error.Busy;
            if (self.stream != null) return error.Busy;
            if (reports.len > self.hid_queue.len) return error.TooManyReports;
            @memcpy(self.hid_queue[0..reports.len], reports);
            self.hid_len = reports.len;
            self.hid_pos = 0;
            self.hid_next_at = 0;
            self.hid_req_multi = false;
            self.hid_req = .pending;
            self.hid_err = null;
        }

        fn finishHid(self: *Self, e: ?anyerror) void {
            self.hid_req_multi = false;
            self.hid_req = if (e == null) .sent else .failed;
            self.hid_err = e;
            self.hid_aborting = false;
            self.hid_abort_err = null;
        }

        /// Replace what is left of the HID sequence with the releases for what is held, so a
        /// press is always followed by its release (stop, send error, device loss). The request
        /// ends with `why` once they are out.
        fn abortHid(self: *Self, why: anyerror) void {
            var rb: [2]protocol.HidReport = undefined;
            const rel = self.hid_held.releases(&rb);
            if (rel.len == 0) {
                if (self.hid_req == .pending) self.finishHid(why);
                return;
            }
            @memcpy(self.hid_queue[0..rel.len], rel);
            self.hid_len = rel.len;
            self.hid_pos = 0;
            self.hid_req = .pending;
            self.hid_aborting = true;
            self.hid_abort_err = why;
            self.hid_retried = false;
            self.log(.warn, "hid: sequence cut short ({s}); sending the release report(s)", .{@errorName(why)});
        }

        /// IssueHidCmd does not wait for the transmit lock (@0x8e07): HID reports go out
        /// between polls even while a transmit request waits for its grant.
        fn sendHid(self: *Self, now: u64) void {
            if (now < self.hid_next_at) return;
            if (self.hid_req != .pending) {
                if (self.cad_pos != null) return self.sendCad(now);
                return self.sendStream(now);
            }
            const r = self.hid_queue[self.hid_pos];
            const t = self.t.?;
            const saved = t.policy;
            if (self.hid_req_multi) t.policy.key_rollover = protocol.key_slots;
            defer t.policy = saved;
            // A release may run an owed reset early (G7-T2); nothing else may (G8-T1).
            const sent = if (self.hid_aborting) t.sendHidRelease(r) else t.sendHidReport(r);
            sent catch |e| {
                // The transport owes a Reset Recovery (G6-T1): nothing was sent; keep the report
                // (a release above all) and try again once the reset has run.
                if (e == error.RecoveryPending) {
                    self.noteRecoveryPending("IssueHidCmd");
                    // A release with something held on the other PC: let the owed reset run early
                    // (at most once per 10 s, for this release only), or the other PC auto-repeats
                    // the key for up to 10 s (G7-T2, G8-T1).
                    if (@hasField(T, "release_waiting") and self.hid_aborting and self.hid_held.any()) t.release_waiting = true;
                    self.hid_next_at = now + recovery_retry_ms;
                    return;
                }
                self.cmdError("IssueHidCmd", e);
                // The report may have reached the other PC before the error: count what it
                // would hold as held (never clear on an error). A gate refusal never reached the wire.
                if (!isRefusal(e)) {
                    var maybe = self.hid_held;
                    maybe.noteSent(r);
                    self.hid_held.key = self.hid_held.key or maybe.key;
                    self.hid_held.button = self.hid_held.button or maybe.button;
                }
                // Device gone: `hid_held` survives; the releases go out after the reopen.
                if (self.lost) return;
                self.hid_next_at = now + hid_gap_ms;
                if (self.hid_aborting) {
                    // One retry of a failed release (the transport already ran BOT recovery).
                    if (!self.hid_retried) {
                        self.hid_retried = true;
                        return;
                    }
                    // Give this release up (it stays marked held) and go on with the next one: the
                    // app runs its releases independently (HidCmdProc @0x17da9, @0x17de3).
                    self.hid_pos += 1;
                    self.hid_retried = false;
                    if (self.hid_pos == self.hid_len) self.finishHid(self.hid_abort_err orelse e);
                    return;
                }
                self.abortHid(e);
                return;
            };
            self.hid_held.noteSent(r);
            self.hid_pos += 1;
            self.hid_retried = false;
            self.hid_next_at = now + hid_gap_ms;
            if (self.hid_pos == self.hid_len) self.finishHid(if (self.hid_aborting) self.hid_abort_err else null);
        }

        /// One report of the Ctrl+Alt+Delete sequence; it goes between the reports of a mouse
        /// stream, like the app's IssueHidCmd calls (they bypass the forwarding gate).
        fn sendCad(self: *Self, now: u64) void {
            const i = self.cad_pos.?;
            const r = cad_reports[i];
            self.hid_next_at = now + hid_gap_ms;
            self.t.?.sendHidReport(r) catch |e| {
                self.cmdError("IssueHidCmd", e);
                self.cad_pos = null;
                if (!isRefusal(e)) self.hid_held.key = true;
                if (self.lost) return;
                // Whatever got through is released (the ledger's all-up).
                if (self.hid_held.any()) self.abortHid(e);
                return;
            };
            self.hid_held.noteSent(r);
            self.cad_pos = if (i + 1 < cad_reports.len) i + 1 else null;
        }

        /// Start pulling reports from `src` (mouse crossing).
        pub fn attachStream(self: *Self, src: HidSource) error{ NoDevice, Busy }!void {
            if (self.t == null or self.phase == .idle) return error.NoDevice;
            if (self.stream != null) return error.Busy;
            if (self.hid_req == .pending and !self.hid_aborting) return error.Busy;
            self.stream = src;
            self.stream_carry = null;
        }

        /// Stop pulling (the capture ended) and release what the wire holds. `ended` is not
        /// called: the owner asked for it.
        pub fn detachStream(self: *Self, why: anyerror) void {
            if (self.stream == null) return;
            self.stream = null;
            self.stream_carry = null;
            if (self.hid_held.any() and !(self.hid_req == .pending and self.hid_aborting)) self.abortHid(why);
        }

        /// End the stream from the session's side: tell the owner, then release.
        fn endStream(self: *Self, why: anyerror) void {
            const s = self.stream orelse return;
            self.stream = null;
            self.stream_carry = null;
            s.ended(s.ctx, why);
            if (self.t != null and !self.lost and self.hid_held.any() and !(self.hid_req == .pending and self.hid_aborting)) self.abortHid(why);
        }

        fn sendStream(self: *Self, now: u64) void {
            const s = self.stream orelse return;
            if (self.jobPacketDue(now)) return;
            // `HidPiggyback`: mid-way through a peer stream the next step reads on, and that read
            // carries the report (no type 2 between the reads of a stream, as the app).
            if (self.settings.hid_piggyback and self.rx_chain != null) return;
            const r = self.stream_carry orelse (s.next(s.ctx) orelse return);
            self.stream_carry = null;
            self.t.?.sendHidReport(r) catch |e| {
                self.cmdError("IssueHidCmd", e);
                if (!isRefusal(e)) {
                    var maybe = self.hid_held;
                    maybe.noteSent(r);
                    self.hid_held.key = self.hid_held.key or maybe.key;
                    self.hid_held.button = self.hid_held.button or maybe.button;
                }
                self.hid_next_at = now + self.settings.stream_gap_ms;
                // Device gone: `hid_held` survives; the releases go out after the reopen.
                self.endStream(e);
                return;
            };
            self.hid_held.noteSent(r);
            self.counters.hid_stream += 1;
            self.hid_next_at = now + self.settings.stream_gap_ms;
        }

        fn piggySelf(ctx: *anyopaque) *Self {
            return @ptrCast(@alignCast(ctx));
        }

        /// The transport's piggyback hook (`HidPiggyback`): the stream's next report for a type 0, 1
        /// or 4 command, at its slot. Never while a batch, a release sequence or Ctrl+Alt+Delete is
        /// pending: those go as type 2 only (a release keeps the type-2 retry and the early owed
        /// reset). A report the gate would refuse stays for the type-2 path, which ends the stream.
        fn piggyTake(ctx: *anyopaque, _: protocol.CommandType) ?protocol.HidReport {
            const self = piggySelf(ctx);
            if (!self.settings.hid_piggyback) return null;
            const s = self.stream orelse return null;
            if (self.hid_req == .pending or self.cad_pos != null) return null;
            const t = self.t orelse return null;
            const now = self.freshNow(self.step_now);
            if (now < self.hid_next_at) return null;
            const r = self.stream_carry orelse (s.next(s.ctx) orelse return null);
            self.stream_carry = null;
            if (!protocol.isAllowedHidReportWith(t.policy, &r)) {
                self.stream_carry = r;
                return null;
            }
            self.piggy_taken_at = now;
            self.piggy_due = self.hid_next_at;
            return r;
        }

        /// After the command that carried `r`. Not sent: offered again first. Passed: on the wire.
        /// Failed: it may have reached the other PC (the app completes the request whatever the
        /// result, @0x8dd4..0x8dfd), so it counts as held, and a report that may have changed a key or
        /// button goes out again first as a state copy (motion and wheel zeroed; idempotent).
        fn piggyDone(ctx: *anyopaque, r: protocol.HidReport, cbw_sent: bool, ok: bool) void {
            const self = piggySelf(ctx);
            if (!cbw_sent) {
                self.stream_carry = r;
                return;
            }
            self.hid_next_at = nextSlot(self.piggy_due, self.piggy_taken_at, self.settings.stream_gap_ms);
            if (ok) {
                self.hid_held.noteSent(r);
                self.counters.hid_piggyback += 1;
                return;
            }
            self.counters.hid_piggyback_failed += 1;
            const before = self.hid_held;
            var maybe = self.hid_held;
            maybe.noteSent(r);
            self.hid_held.key = before.key or maybe.key;
            self.hid_held.button = before.button or maybe.button;
            self.stream_carry = stateResend(before, r);
        }

        /// Crossing is enabled: all keys and buttons up after a device open (unless a release
        /// sequence is already queued).
        fn queueAllUp(self: *Self) void {
            if (!self.settings.hid_all_up_on_open or self.hid_req == .pending) return;
            const all_up = [_]protocol.HidReport{ protocol.HidHeld.key_release, protocol.HidHeld.button_release };
            @memcpy(self.hid_queue[0..all_up.len], &all_up);
            self.hid_len = all_up.len;
            self.hid_pos = 0;
            self.hid_next_at = 0;
            self.hid_req = .pending;
            self.hid_err = null;
            self.hid_aborting = true;
            self.hid_abort_err = null;
            self.hid_retried = false;
            // Both count as held until they are out (the ledger may not know what the peer holds).
            self.hid_held = .{ .key = true, .button = true };
            self.log(.debug, "hid: all keys and buttons up after the device open (mouse crossing is enabled)", .{});
        }

        /// Send a 0x50 MouseCross with the entry point (0..4095 each). Linked only: the app sends it
        /// only while connected (`checkMouseState` @0xfd98). The result is `cross_req`.
        pub fn requestMouseCross(self: *Self, x: u16, y: u16) error{ NotLinked, Busy }!void {
            if (self.t == null or !self.connected) return error.NotLinked;
            if (self.cross_req == .pending) return error.Busy;
            self.cross_req = .pending;
            self.cross_x = x;
            self.cross_canceled = false;
            self.cross_y = y;
            self.cross_err = null;
        }

        /// Send clipboard text (`SendDpClipboard` @0x17631, format 7): `data` is UTF-16LE with the
        /// 2-byte NUL, at most `packet.max_clip_bytes`. Linked only. Result in `clip_req`.
        pub fn requestClipboard(self: *Self, data: []const u8) error{ NotLinked, Busy, NoBuffer, TooLarge }!void {
            return self.requestClipboardFormat(data, packet.clip_format_text);
        }

        /// Format 2: an image as a DIB (`SendClipboardDataWithImage` @0x6a62), at most
        /// `packet.max_clip_image`. Not to a peer whose ConnectType is 4 (`GetClipboardData`
        /// @0x701a: no image sends).
        pub fn requestClipboardFormat(self: *Self, data: []const u8, format: u8) error{ NotLinked, Busy, NoBuffer, TooLarge }!void {
            // Only the formats we send (gate P3 r3 G3-W6).
            if (format != packet.clip_format_text and format != packet.clip_format_dib) return error.TooLarge;
            if (self.t == null or !self.connected) return error.NotLinked;
            if (self.clip_req == .pending) return error.Busy;
            if (self.clip_buf == null) return error.NoBuffer;
            const cap: u64 = if (format == packet.clip_format_dib) packet.max_clip_image else packet.max_clip_bytes;
            if (data.len == 0 or data.len > cap) return error.TooLarge;
            if (format == packet.clip_format_dib) if (self.peer) |p| if (p.connect_type == packet.connect_type_no_images) return error.NotLinked;
            self.clip_format = format;
            self.clip_req = .pending;
            self.clip_data = data;
            self.clip_err = null;
        }

        fn finishClip(self: *Self, e: ?anyerror) void {
            self.clip_req = if (e == null) .sent else .failed;
            self.clip_err = e;
            self.clip_data = &.{};
        }

        /// Data bytes per packet: the peer's MaxPacketSize (and our cap) minus the 0x18 header.
        fn clipChunk(self: *const Self) u32 {
            var m: u32 = self.timing.max_packet;
            if (self.peer) |p| if (p.max_transfer >= packet.min_len) {
                m = @min(m, p.max_transfer);
            };
            m = @min(m, @as(u32, @intCast(if (self.clip_buf) |b| b.len else packet.min_len)));
            return (m - packet.data_offset) / @sizeOf(u16) * @sizeOf(u16); // whole UTF-16 code units
        }

        /// The data packets of the clipboard stream, after its header went out with a grant: the
        /// stream is active, so they go out without SendCmd (`GlTransmitPacket` @0x189cb).
        /// One data packet per step (an image can be 128 of them): mouse reports go out between
        /// them, and nothing else is transmitted until the stream ends (its receiver reads the
        /// packets of this stream in a row, `ReceiveDpClipboard` @0x178cd).
        fn clipStep(self: *Self, now: u64) void {
            const t = self.t.?;
            const s = &(self.clip_send orelse return);
            const chunk = self.clipChunk();
            const n = @min(chunk, self.clip_data.len - s.pos);
            const rest = self.clip_data.len - s.pos - n;
            const next: u32 = @intCast(@min(chunk, rest));
            const p = packet.clipData(self.clip_buf.?, s.stream, s.seq, self.clip_data[s.pos..][0..n], next);
            t.transmitLong(p) catch |e| {
                self.cmdError("transmit", e);
                self.clip_send = null;
                self.finishClip(e);
                // Close the half-sent stream on the device (FlushCmdReq, as after a failed
                // transmit, @0x18bc1); the link stays.
                if (!self.lost) self.cmdFlush() catch {};
                return;
            };
            self.counters.packets_out += 1;
            // Traffic: the link stays up during a long stream (gate P3 r3 G3-W1). The app refreshes
            // AliveTime this way only during file transfers (@0x18b14..0x18b21); for the clipboard
            // this is ours, and still inside its 3 s 0xC3 rule (r4 FW4-4).
            self.alive_time = now;
            s.pos += n;
            self.clip_next_at = now + self.timing.job_gap;
            s.seq +%= 1;
            if (s.seq == 0) s.seq = 1;
            if (s.pos == self.clip_data.len) {
                self.clip_send = null;
                self.finishClip(null);
            }
        }

        // ---- file jobs (phase 3c) --------------------------------------------------------

        /// Send our offered files (`SendfilesProcess` @0x132d7) after the peer's 0x42. Linked
        /// only; `job_buf` must be set. The result is `job_req` (+ a `job_end` event).
        pub fn requestJob(self: *Self, src: JobSource) error{ NotLinked, Busy, NoBuffer }!void {
            if (self.t == null or !self.connected) return error.NotLinked;
            if (self.job_out != null) return error.Busy;
            if (self.job_buf == null) return error.NoBuffer;
            self.job_out = .{ .src = src };
            self.tx_bucket = self.newBucket();
            self.job_req = .pending;
            self.job_err = null;
            self.counters.jobs_out += 1;
        }

        /// Cancel our job: the next packet is the canceled last one (flags 0x03, @0x15b42).
        pub fn cancelJob(self: *Self) void {
            const j = &(self.job_out orelse return);
            if (j.stream == 0) return self.finishJob(error.Canceled);
            j.src.cancel(j.src.ctx);
            if (j.paused_since != null or j.resend_backup > 0) {
                // The failed packet is not sent again: the canceled one replaces it.
                j.pending = null;
                j.paused_since = null;
                j.resend_backup = 0;
                j.fails = 0;
                j.active = false;
            }
        }

        fn finishJob(self: *Self, e: ?anyerror) void {
            if (self.job_out == null) return;
            self.job_out = null;
            self.job_req = if (e == null) .sent else .failed;
            self.job_err = e;
            self.push(.{ .job_end = .{ .incoming = false, .err = e } });
        }

        /// 0x42 PasteFiles: ask the peer for its offered files (`SendDpPasteFiles` @0x17992).
        pub fn requestPaste(self: *Self) error{ NotLinked, Busy }!void {
            if (self.t == null or !self.connected) return error.NotLinked;
            // Not while we send a job (`SendDpPasteFiles` @0x179e3..0x179f3; gate P3 r2 W2-8).
            if (self.paste_req == .pending or self.job_in != null or self.job_out != null) return error.Busy;
            self.paste_req = .pending;
            self.paste_err = null;
        }

        /// Drop a queued 0x42 that has not gone out (the daemon's paste timeout).
        pub fn cancelPaste(self: *Self) void {
            if (self.paste_req != .pending) return;
            self.paste_req = .failed;
            self.paste_err = error.Canceled;
            self.paste_relink_until = null;
        }

        /// 0x41 format 1: tell the peer we have files to paste (`SendClipboardDataWithFiles`).
        pub fn requestAnnounce(self: *Self) error{NotLinked}!void {
            if (self.t == null or !self.connected) return error.NotLinked;
            self.announce_req = .pending;
            self.announce_err = null;
        }

        /// Cancel the job we receive (the Cancel button, `-[PasteWindowController cancel:]`):
        /// type 5, then 0x85 code 2; the rest of its packets is dropped.
        pub fn cancelIncoming(self: *Self) void {
            self.cancelIncomingWith(error.Canceled);
        }

        fn cancelIncomingWith(self: *Self, why: anyerror) void {
            const s = self.job_in orelse return;
            self.refuseJob(s);
            self.push(.{ .job_end = .{ .incoming = true, .err = why } });
        }

        fn refuseJob(self: *Self, s: u32) void {
            std.debug.assert(s != 0);
            if (self.job_in == s) self.job_in = null;
            self.addRefused(s);
            const c = self.holdCancel(s);
            c.aborted = false;
            // Paused already: the stream is stopped, so `GlAbortTransfer` returns without sending
            // (TransferStop set, @0x196d9); only the 0x85 code 2 goes out, no code 0.
            if (self.pace_resume == s) {
                self.pace_resume = null;
                c.aborted = true;
            }
            // Its code 0 is not owed any more: no wake for it (gate P3 r8 G8-P1). Another stream's
            // code 0 still owed keeps its wake (gate P3 r9 I-P1c).
            if (self.pace_resume == null) self.pace_resume_at = null;
        }

        fn addRefused(self: *Self, s: u32) void {
            if (self.isRefused(s)) return;
            self.job_refused[1] = self.job_refused[0];
            self.job_refused[0] = s;
        }

        fn isRefused(self: *const Self, s: u32) bool {
            for (self.job_refused) |r| if (r == s) return true;
            return false;
        }

        fn unrefuse(self: *Self, s: u32) void {
            for (&self.job_refused) |*r| if (r.* == s) {
                r.* = null;
            };
        }

        /// The held cancel of stream `s`.
        fn cancelFor(self: *Self, s: u32) ?*HeldCancel {
            for (self.cancels[0..self.n_cancels]) |*c| if (c.stream == s) return c;
            return null;
        }

        /// The cancel of `s`, queued behind the older one (a third drops the oldest; it cannot
        /// happen: only a paused job holds a cancel back).
        fn holdCancel(self: *Self, s: u32) *HeldCancel {
            if (self.cancelFor(s)) |c| return c;
            if (self.n_cancels == self.cancels.len) {
                self.log(.warn, "file job: the cancel of stream {d} dropped (two others wait)", .{self.cancels[0].stream});
                self.dropCancel(self.cancels[0].stream);
            }
            self.cancels[self.n_cancels] = .{ .stream = s };
            self.n_cancels += 1;
            return &self.cancels[self.n_cancels - 1];
        }

        /// The cancel of `s` is done (its code 2 went out, or its type 5 failed: then the app sends
        /// no 0x85, @0x5034..0x503e).
        fn dropCancel(self: *Self, s: u32) void {
            var k: usize = 0;
            for (self.cancels[0..self.n_cancels]) |c| if (c.stream != s) {
                self.cancels[k] = c;
                k += 1;
            };
            self.n_cancels = k;
            self.disarmResume();
        }

        /// The stream of the cancel that goes out next.
        pub fn heldCancel(self: *const Self) ?u32 {
            if (self.n_cancels == 0) return null;
            return self.cancels[0].stream;
        }

        fn clearCancel(self: *Self) void {
            self.n_cancels = 0;
            self.disarmResume();
        }

        /// No 0x85 code 0 stays allowed past the pause it belongs to (gate P3 r7 I3).
        fn disarmResume(self: *Self) void {
            if (@hasField(T, "resume_armed")) if (self.t) |t| {
                t.resume_armed = false;
            };
        }

        fn clearPace(self: *Self) void {
            self.pace_resume = null;
            self.pace_resume_at = null;
            self.pace_start = null;
            self.job_file_left = 0;
        }

        /// A full bucket at the configured `FileRateLimit` (depth: 100 ms worth, at least one of
        /// our largest packets).
        fn newBucket(self: *const Self) throttle.TokenBucket {
            return throttle.TokenBucket.init(self.settings.file_rate_mbps, self.timing.max_packet);
        }

        /// The receive bucket holds twice as much (200 ms worth) and a pause resumes at half of it:
        /// a sender limited to the same rate bursts at most its own depth (100 ms worth) after a
        /// pause, which then never runs this bucket dry, and the bucket keeps filling while the
        /// sender comes back (no time lost). One full bucket would pause such a sender after every
        /// burst; resuming at one packet would pause every few packets.
        fn newRxBucket(self: *const Self) throttle.TokenBucket {
            return throttle.TokenBucket.initMs(self.settings.file_rate_mbps, self.timing.max_packet, 2 * throttle.depth_ms);
        }

        /// The received job is rate limited: a limit is set and pacing (R5) is on. Without pacing
        /// there is no app-shaped way to slow the sender, so the receive side is not limited.
        fn rxLimited(self: *const Self) bool {
            return self.paceMs() != 0 and self.rx_bucket.limited();
        }

        /// The pacing limit in effect (0 = off). The shorter pause while forwarding only without
        /// `HidPiggyback`: with it the reports ride on the reads of the stream.
        fn paceMs(self: *const Self) u64 {
            if (!self.settings.receiver_pacing) return 0;
            if (self.stream == null or self.settings.hid_piggyback) return self.timing.pace_ms;
            return @min(self.timing.pace_ms, self.timing.pace_forwarding_ms);
        }

        /// Receiver pacing (R5), the check `GlReceiveAndWriteFile` runs before every
        /// `ReceiveFileData` (@0x536b..0x53c0): the next packet of `stream` is a 0x88 of the job we
        /// receive and more than `pace_ms` passed since `CommandStartTime`, or the writer's ring is
        /// too full for it (`JobSink.backlog`; the app pauses when its ring has no free chunk,
        /// @0x53e8). (The app's third reason, a writer error, ends the job here instead.)
        /// FileRateLimit adds a second reason, ours: the data written ran ahead of the limit (the
        /// receive bucket is below zero). The pause is the same (type 5, then 0x85 code 0), so the
        /// sender sees nothing the app's receiver would not send (the app pauses on a full writer ring
        /// the same way, @0x53e8). Below zero, not "too few for the next packet": a sender that keeps
        /// to the same limit itself (ours, at its default) is then never paused for it.
        fn paceDue(self: *Self, stream: u32, now: u64) ?PaceWhy {
            const ms = self.paceMs();
            if (ms == 0) return null;
            const s = self.job_in orelse return null;
            if (s != stream or self.job_file_left == 0 or self.pace_resume != null) return null;
            const t = self.freshNow(now);
            if (self.pace_start) |start| if (t -| start > ms) return .timer;
            if (self.sinkBacklog(.full)) return .backlog;
            if (self.rxLimited() and self.rx_bucket.level(t) < 0) return .rate;
            return null;
        }

        const PaceWhy = enum { timer, backlog, rate };

        fn sinkBacklog(self: *const Self, b: Backlog) bool {
            const s = self.job_sink orelse return false;
            const f = s.backlog orelse return false;
            return f(s.ctx, b);
        }

        /// The pause (@0x542c..0x54ae): type 5 ends the job's stream (`GlAbortTransfer`: the peer's
        /// packet on its way fails, so it waits for our 0x85); `SetPausedStreamId`,
        /// `ClearCmmandStartTime`. The 0x85 code 0 goes out with the next transmit slot, after the
        /// stream ended and the writer's ring is half free (`ReceiveFileData` @0x4cbe; `aliveProc`).
        /// Returns true when the stream ended (the type 5 passed). A failed type 5 is a job error and
        /// no 0x85 goes out (@0x5539: return 3); nothing ended the stream, so it is followed on and
        /// its packets dropped as a refused job's.
        fn pauseIncoming(self: *Self, now: u64, why: PaceWhy, next_len: u32) bool {
            const s = self.job_in.?;
            self.counters.pauses += 1;
            if (why == .rate) self.counters.rate_pauses += 1;
            if (why == .backlog) self.counters.backlog_pauses += 1;
            self.pace_need = @min(self.job_file_left, next_len -| packet.data_offset);
            self.t.?.abortTransfer() catch |e| {
                self.cmdError("AbortTransfer (pause)", e);
                if (self.lost) return true;
                self.log(.err, "file job: the pause of stream {d} failed; job ended", .{s});
                self.job_in = null;
                self.addRefused(s);
                self.clearPace();
                self.push(.{ .job_end = .{ .incoming = true, .err = e } });
                return false;
            };
            self.rx_chain = null;
            self.chainEnded(now);
            self.pace_start = null;
            self.pace_resume = s;
            return true;
        }

        /// Our job (`SendfilesProcess` @0x132d7 with `TransmitDataWithResp` @0x16dc5 per packet).
        fn jobWork(self: *Self, now: u64) void {
            const j = &(self.job_out orelse return);
            if (!self.connected) return self.finishJob(error.NotLinked);
            // An 0x85 code 0 asked for the backup: it goes first, with a new grant (S2), once the data
            // that follows it is read ahead (the resume gate).
            if (j.resend_backup > 0) {
                if (!self.jobGate(now)) return;
                return self.startTx(.job, now);
            }
            if (j.paused_since) |p| {
                // A packet was not taken: no resend of our own (S1, `GlTransmitPacketEnd`
                // @0x18ca8..0x18d61); only the peer's 0x85 goes on, else the job ends.
                if (now -| p >= self.timing.job_retry * self.timing.job_tries) {
                    self.log(.err, "file job: no answer from the other PC for {d} ms; job ended", .{now -| p});
                    self.finishJob(error.Timeout);
                    self.cmdFlush() catch {};
                }
                return;
            }
            if (now < self.job_next_at) return;
            if (j.pending == null and j.stream != 0) {
                // Never waits for the disk: a packet not read yet is asked for again later (HID and
                // everything else go on meanwhile). Mid-chain the receiver waits for it in its read.
                switch (j.src.next(j.src.ctx, self.job_buf.?, j.stream, j.seq)) {
                    .pkt => |p| j.pending = p,
                    .not_ready => return self.jobNotReady(now),
                    .over => return self.finishJob(null),
                }
                j.waiting = false;
                j.stalled_since = null;
            }
            // FileRateLimit: a data packet waits until the bucket holds its payload; it is sent as
            // built (never split or changed), and nothing more is read from the file meanwhile.
            if (j.pending) |p| if (dataBytes(p)) |n| {
                const w = self.tx_bucket.waitMs(now, n);
                if (w > 0) {
                    self.counters.rate_waits += 1;
                    self.job_next_at = now + w;
                    return;
                }
            };
            // The 0x44 (stream not assigned yet) and any packet of an inactive stream need a grant,
            // and the resume gate.
            if (j.stream == 0 or !j.active) {
                if (!self.jobGate(now)) return;
                return self.startTx(.job, now);
            }
            self.sendJobPacket(now);
        }

        /// Resume gate (ours; 2gb-run2): our job stream is a chain (each packet announces the next),
        /// and the receiver sits in a blocking read for the next packet, its mouse forwarding
        /// stalled, until it comes. So the chain (re)starts (the 0x44, the backup resend after an
        /// 0x85 code 0, the first packet of a stream that stopped) only once the source has the
        /// packets after the pending one read ahead: `gateBytes` of data, the rest of the job, or
        /// all it can hold. After `job_gate_start_ms` / `job_gate_resume_ms` it starts anyway. Mid-
        /// chain a packet not read yet still makes the receiver wait (`jobNotReady`), but only for a
        /// disk stall that begins during a burst.
        fn jobGate(self: *Self, now: u64) bool {
            const j = &self.job_out.?;
            const ready = j.src.ready orelse return true;
            if (j.gate_since != null and now < self.job_next_at) return false;
            if (ready(j.src.ctx, self.gateBytes())) {
                if (j.gate_since != null) j.waiting = false;
                j.gate_since = null;
                return true;
            }
            const since = j.gate_since orelse blk: {
                self.counters.gate_waits += 1;
                j.gate_since = now;
                break :blk now;
            };
            const limit = if (j.stream == 0) self.timing.job_gate_start_ms else self.timing.job_gate_resume_ms;
            if (now -| since >= limit) {
                self.counters.gate_timeouts += 1;
                self.log(.warn, "file job: the data to send was not read ahead within {d} ms; the stream starts anyway", .{limit});
                j.gate_since = null;
                j.waiting = false;
                return true;
            }
            j.waiting = true;
            self.job_next_at = @min(now + self.timing.job_wait_ms, since + limit);
            return false;
        }

        /// The data read ahead before our job stream (re)starts: what goes out in one receiver pause
        /// period while it forwards the mouse (`pace_forwarding_ms`, the case where its stall
        /// matters) at FileRateLimit: 5 MB = 10 packets of 0x80000 at 50 MB/s. Unlimited: as much as
        /// the source holds.
        fn gateBytes(self: *const Self) u64 {
            const mbps = self.settings.file_rate_mbps;
            if (mbps == 0) return std.math.maxInt(u64);
            return @as(u64, mbps) * throttle.mb * self.timing.pace_forwarding_ms / std.time.ms_per_s;
        }

        /// The grant for our job: assign the stream with the 0x44, announce a long packet of an
        /// inactive stream with 0x84 first (`GlTransmitPacket` @0x18959..0x189a9).
        fn jobGranted(self: *Self, now: u64) void {
            self.tx = null;
            self.last_tx_end = now;
            const j = &(self.job_out orelse {
                // Canceled while waiting for the grant.
                self.cmdFlush() catch {};
                return;
            });
            if (j.resend_backup > 0) return self.sendBackup(now);
            if (j.stream == 0) {
                j.stream = self.stream_ids.next();
                j.seq = 1;
            }
            if (j.pending == null) {
                switch (j.src.next(j.src.ctx, self.job_buf.?, j.stream, j.seq)) {
                    .pkt => |p| j.pending = p,
                    .not_ready => {
                        // The grant came but the packet is not read yet: give it back; the packet
                        // asks for a new grant once it is.
                        self.cmdFlush() catch {};
                        return self.jobNotReady(now);
                    },
                    .over => {
                        self.cmdFlush() catch {};
                        return self.finishJob(null);
                    },
                }
                j.waiting = false;
            }
            const p = j.pending.?;
            if (p.len != packet.min_len) {
                const a = packet.streamAnnounce(j.stream, @intCast(p.len));
                self.t.?.transmitPacket(&a) catch |e| {
                    self.cmdError("transmit (0x84)", e);
                    return self.jobFailed(e, now);
                };
                self.counters.packets_out += 1;
            }
            self.sendJobPacket(now);
        }

        /// The source has the next packet not ready (its file or chunk is not read yet): ask again
        /// after `job_wait_ms`, or at once when the source says it has more (`jobDataReady`).
        fn jobNotReady(self: *Self, now: u64) void {
            const j = &self.job_out.?;
            if (!j.waiting) self.counters.job_data_waits += 1;
            j.waiting = true;
            self.job_next_at = now + self.timing.job_wait_ms;
            if (!j.active) {
                j.stalled_since = null;
                return;
            }
            const since = j.stalled_since orelse now;
            j.stalled_since = since;
            if (now -| since < self.timing.job_stall_ms) {
                self.job_next_at = @min(self.job_next_at, since + self.timing.job_stall_ms);
                return;
            }
            const give_up = j.src.give_up orelse return;
            if (j.gave_up) return;
            j.gave_up = true;
            self.counters.job_stalls += 1;
            self.log(.err, "file job: the disk did not deliver the next packet for {d} ms; ending the job (0x07 status 2) before the other PC's read fails", .{now -| since});
            give_up(j.src.ctx);
            self.job_next_at = now;
        }

        /// The job source has read more (the reader's eventfd): a packet that was not ready is asked
        /// for at the next step.
        pub fn jobDataReady(self: *Self, now: u64) void {
            const j = &(self.job_out orelse return);
            if (!j.waiting) return;
            self.job_next_at = @min(self.job_next_at, now);
        }

        /// Type 0 with the pending job packet (the stream is active, or the grant came).
        fn sendJobPacket(self: *Self, now: u64) void {
            const t = self.t.?;
            const j = &self.job_out.?;
            const p = j.pending.?;
            const sent = if (p.len == packet.min_len) t.transmitPacket(p[0..packet.min_len]) else t.transmitLong(p);
            sent catch |e| {
                self.cmdError("transmit (file job)", e);
                return self.jobFailed(e, now);
            };
            const h = packet.parseHeader(p).?;
            self.counters.packets_out += 1;
            self.counters.job_packets_out += 1;
            self.alive_time = now;
            if (dataBytes(p)) |n| self.tx_bucket.take(now, n);
            if (j.fails > 0) self.counters.job_resends += 1;
            // The backup: a copy of the last packet that went out, with its TxSeq (@0x18e1e..0x18e3a).
            if (self.job_backup) |b| if (b.len >= p.len) {
                @memcpy(b[0..p.len], p);
                j.backup_len = p.len;
            };
            j.pending = null;
            j.paused_since = null;
            j.fails = 0;
            j.active = h.next_size != 0 and !h.last();
            j.seq = nextSeq(j.seq);
            self.job_next_at = now + self.timing.job_gap;
            if (h.last()) self.finishJob(if (h.ty == .file_end) null else error.Canceled);
        }

        /// The pending packet (or its 0x84) was not taken: the stream is no longer active; wait for
        /// the peer's 0x85 (`GlTransmitPacketEnd` @0x18c5a..0x18d61). After `job_rounds` failed
        /// transmits of the same packet the job ends (`TransmitDataWithResp` @0x16dc5: code 3).
        fn jobFailed(self: *Self, e: anyerror, now: u64) void {
            if (self.lost) return;
            const j = &self.job_out.?;
            // The gate refused it: it never will take it (gate P3 r2 W2-9).
            if (isRefusal(e)) {
                self.finishJob(e);
                self.cmdFlush() catch {};
                return;
            }
            j.active = false;
            j.fails += 1;
            if (j.fails >= job_rounds) {
                self.log(.err, "file job: packet {d} not taken {d} times; job ended", .{ j.seq, j.fails });
                self.finishJob(error.Timeout);
                self.cmdFlush() catch {};
                return;
            }
            j.paused_since = now;
            self.log(.debug, "file job: packet {d} not taken; waiting for the other PC (0x85)", .{j.seq});
        }

        /// Resend the backup after an 0x85 code 0 (`GlTransmitPacket(backup, retrans=1)`
        /// @0x18dc3): 0x84 first when it is longer than 0x800, then the backup as it was (its TxSeq,
        /// nothing advanced). Then, 1 ms later, the pending packet on the stream it opened
        /// (`TransmitDataWithResp` @0x16e48).
        fn sendBackup(self: *Self, now: u64) void {
            const t = self.t.?;
            const j = &self.job_out.?;
            const b = self.job_backup.?[0..j.backup_len];
            if (b.len != packet.min_len) {
                const a = packet.streamAnnounce(j.stream, @intCast(b.len));
                t.transmitPacket(&a) catch |e| {
                    self.cmdError("transmit (0x84 of the backup)", e);
                    return self.backupFailed(e, now);
                };
                self.counters.packets_out += 1;
            }
            const sent = if (b.len == packet.min_len) t.transmitPacket(b[0..packet.min_len]) else t.transmitLong(b);
            sent catch |e| {
                self.cmdError("transmit (file job backup)", e);
                return self.backupFailed(e, now);
            };
            const h = packet.parseHeader(b).?;
            self.counters.packets_out += 1;
            self.counters.job_resends += 1;
            self.alive_time = now;
            self.log(.debug, "file job: packet {d} sent again (the other PC asked for it)", .{h.tx_seq});
            j.resend_backup = 0;
            j.active = h.next_size != 0 and !h.last();
            self.job_next_at = now + 1;
        }

        fn backupFailed(self: *Self, e: anyerror, now: u64) void {
            if (self.lost) return;
            const j = &self.job_out.?;
            if (isRefusal(e)) {
                self.finishJob(e);
                self.cmdFlush() catch {};
                return;
            }
            j.active = false;
            j.resend_backup -= 1;
            // After the last try the pending packet goes anyway (a new grant).
            if (j.resend_backup == 0) self.job_next_at = now + 1;
        }

        /// An 0x85 code 0 (or code 1 when the backup is no 0x88): resend the backup, then the
        /// pending packet (S2). Nothing pending: only the backup (`ReceiveData` @0x195b6).
        fn jobResend(self: *Self, code: u8) void {
            const j = &self.job_out.?;
            if (j.resend_backup > 0) return;
            j.paused_since = null;
            j.active = false;
            if (j.backup_len == 0) {
                self.log(.debug, "file job: the other PC asks for a resend (code {d}); no packet went out yet", .{code});
                return;
            }
            self.log(.debug, "file job: the other PC asks for a resend (code {d}): the last packet it got first", .{code});
            j.resend_backup = backup_tries;
        }

        /// A 0x85 for our job (`GlTransmitPacketEnd` @0x18c9f, `TransmitDataWithResp` @0x16dc5).
        fn jobResponse(self: *Self, code: u8, now: u64) void {
            _ = now;
            const j = &(self.job_out orelse return);
            const backup_not_data = j.backup_len != 0 and self.job_backup.?[packet.type_offset] != @intFromEnum(packet.Type.data);
            switch (code) {
                0 => self.jobResend(code),
                1 => if (j.paused_since != null and backup_not_data) {
                    // Code 1 with a backup that is no 0x88 resends like code 0 (@0x18d87..0x18da6).
                    self.jobResend(code);
                } else {
                    j.src.skip(j.src.ctx);
                    // A built data packet of the skipped file is not sent.
                    if (j.pending) |p| if (p[packet.type_offset] == @intFromEnum(packet.Type.data)) {
                        j.pending = null;
                    };
                    if (j.paused_since != null and j.pending == null) {
                        j.paused_since = null;
                        j.active = false;
                        // The failed packet is gone: its failed transmits do not count for the next
                        // packet (job_rounds, job_resends).
                        j.fails = 0;
                    }
                },
                else => {
                    self.log(.warn, "file job: the other PC canceled it (code {d})", .{code});
                    self.finishJob(if (code == packet.resp_cancel) error.PeerCanceled else error.PeerError);
                },
            }
        }

        /// The 0x50 asked for is no longer wanted (gate X6): dropped if it has not gone out. A
        /// transmit already waiting for its grant is closed with FlushCmdReq when the grant comes.
        pub fn cancelMouseCross(self: *Self) void {
            if (self.cross_req != .pending) return;
            if (self.tx) |tx| if (tx.kind == .mouse_cross) {
                self.cross_canceled = true;
                return;
            };
            self.finishCross(error.Canceled);
        }

        fn finishCross(self: *Self, e: ?anyerror) void {
            self.cross_req = if (e == null) .sent else .failed;
            self.cross_err = e;
        }

        pub fn requestKmKey(self: *Self, key: protocol.KmKey, extended: bool) error{NoDevice}!void {
            if (self.t == null) return error.NoDevice;
            self.km_req = .pending;
            self.km_req_key = key;
            self.km_req_extended = extended;
            self.km_err = null;
        }

        /// Live config change (`GlSetHbConfig`): a new arrangement or clipboard setting applies at
        /// once and, while linked, goes to the peer as 0x53 ChgOrien
        /// (`SetHbConfigOnDefaultValue` @0x1670e..0x1678b).
        pub fn applySettings(self: *Self, s: Settings) void {
            const changed = s.arrangement != self.settings.arrangement or s.clipboard != self.settings.clipboard;
            const rate_changed = s.file_rate_mbps != self.settings.file_rate_mbps;
            self.settings = s;
            // A new FileRateLimit applies to running jobs at once (full buckets at the new rate).
            if (rate_changed) {
                self.tx_bucket = self.newBucket();
                self.rx_bucket = self.newRxBucket();
            }
            if (!self.connected or changed) {
                self.arrangement = s.arrangement;
                self.clipboard = s.clipboard;
            }
            if (self.connected and changed) self.orien_pending = true;
            if (self.t) |t| t.policy = self.policy();
        }

        /// Quit: DpDisconnect if linked (`GlDestroyHostBridgeAp`), then done.
        pub fn beginStop(self: *Self) void {
            if (self.stopping) return;
            self.stopping = true;
            // A HID sequence in progress ends with its releases before the stop completes. A
            // Ctrl+Alt+Delete sequence too: its rest is dropped, what it holds is released (gate P3
            // W-1).
            self.cad_pos = null;
            if (self.hid_req == .pending and !self.hid_aborting) {
                self.abortHid(error.Canceled);
            } else if (self.hid_req != .pending and self.hid_held.any() and self.stream == null) self.abortHid(error.Canceled);
            self.endStream(error.Canceled);
            // A job coming in mid-way: nothing of ours (the 0xC2) can go out before its stream
            // ends, so it is canceled (type 5 ends the stream, `abortIncoming`).
            if (self.rx_chain != null) if (self.job_in) |s| if (s == self.rx_chain_stream) self.cancelIncoming();
            // A job we send: canceled too. Its next packet is the canceled last one (flags 0x03,
            // [0x04] 0), which ends the chain; the 0xC2 waits for that (gate P3 r11 G11-S1).
            if (self.job_out != null) self.cancelJob();
            if (self.t == null or !self.connected) {
                // Nothing to tell the peer; a pending DpConnect attempt is abandoned.
                self.tx = null;
                if (self.t == null or self.hid_req != .pending) self.stop_done = true;
                return;
            }
            self.answer_disconnect = true;
        }

        pub fn nextEvent(self: *Self) ?Event {
            if (self.ev_len == 0) return null;
            const e = self.events[self.ev_head];
            self.ev_head = (self.ev_head + 1) % self.events.len;
            self.ev_len -= 1;
            return e;
        }

        // ---- the loop ------------------------------------------------------------------

        /// Do the work that is due at `now`; returns the time of the next work.
        pub fn step(self: *Self, now: u64) u64 {
            self.step_now = now;
            self.stepInner(now);
            self.noteOwedResets();
            self.checkStatus();
            return self.nextWake(now);
        }

        fn stepInner(self: *Self, step_now: u64) void {
            var now = step_now;
            if (self.t == null or self.lost or self.release) return;
            switch (self.phase) {
                .idle => return,
                .inquiry => {
                    if (now < self.deadline) return;
                    self.doInquiry(now);
                    return;
                },
                .init_switch => {
                    if (now < self.deadline) return;
                    // The app goes on whatever the result (InitSlotCmd @0x8b46).
                    self.cmdSwitchUfp(.init) catch {};
                    if (self.lost) return;
                    self.phase = .init_flush;
                    self.deadline = now + self.timing.init_flush_delay;
                    return;
                },
                .init_flush => {
                    if (now < self.deadline) return;
                    self.cmdFlush() catch {};
                    if (self.lost) return;
                    self.phase = .running;
                    self.next_poll = now + self.timing.poll_start_delay;
                    self.alive_time = now;
                    self.queueAllUp();
                    // AliveProc runs right away (cap: SendCmd 3 ms after the Flush).
                    self.aliveProc(now);
                    return;
                },
                .running => {},
            }
            if (self.rx_chain != null) {
                // A peer stream is mid-way (R1, R3): its next packet is read now, without a
                // GetState, and nothing of ours is transmitted until it ends (a SendCmd while the
                // peer's next packet is pending fails it, filetest-1). HID reports may go.
                self.continueChain(now);
                if (self.lost) return;
                // The reads may have taken a while (each waits for its packet).
                now = self.freshNow(now);
                if (self.rx_chain != null) {
                    self.sendHid(now);
                    return;
                }
            }
            if (self.tx) |tx| if (tx.retry_cmd_at) |at| if (now >= at) {
                self.tx.?.retry_cmd_at = null;
                self.issueSendCmd(now);
                if (self.lost) return;
            };
            // Transmit timeout (`SendCmd` @0x18802: "The other side disconnected.").
            if (self.tx) |tx| if (now >= tx.deadline) {
                self.counters.timeouts += 1;
                self.log(.warn, "transmit request for 0x{x:0>2}: no grant within {d} ms", .{ @intFromEnum(tx.kind.ty()), self.timing.grant_timeout });
                self.txFailed(now);
                if (self.lost) return;
            };
            if (now >= self.next_poll) {
                if (self.ownStreamBusy(now)) {
                    // S3: no GetState between the type 0s of our active job stream (the app pauses
                    // polling while its stream is active, `GlTransmitPacket` @0x18a7c, and resumes
                    // when the stream ends or a packet is not taken, @0x18c5a). The poll stays due.
                    self.counters.polls_skipped += 1;
                } else {
                    self.poll(now);
                    if (self.lost) return;
                    now = self.freshNow(now);
                }
            }
            self.sendHid(now);
            if (self.lost) return;
            // A peer stream started in this poll and is still going on: nothing of ours goes out.
            if (self.rx_chain != null) return;
            self.aliveProc(now);
        }

        /// The next packets of a peer stream left after `rx_rounds` (or a cancel ends it first).
        fn continueChain(self: *Self, now: u64) void {
            if (self.cancelFor(self.rx_chain_stream)) |c| if (!c.aborted) {
                self.abortIncoming(now, c);
            };
            // Receiver pacing (R5): the check runs before every read of the job's next 0x88.
            if (self.rx_chain) |len| if (self.paceDue(self.rx_chain_stream, now)) |why| {
                _ = self.pauseIncoming(now, why, len);
            };
            if (self.lost) return;
            if (self.rx_chain != null) {
                self.counters.chain_resumes += 1;
                const got = self.receive(now);
                self.chain_got = self.chain_got or got;
                if (self.lost or self.rx_chain != null) return;
            }
            const got = self.chain_got;
            self.chain_got = false;
            self.wokenByData(now, got);
        }

        /// Type 5 for the job we cancel or refuse while its stream comes in: the peer's packet on
        /// its way fails, and we leave the stream (`GlAbortTransfer` @0x19689 sets TransferAbort,
        /// `ReceiveData` leaves @0x18fea). The 0x85 code 2 follows once nothing is mid-way.
        fn abortIncoming(self: *Self, now: u64, c: *HeldCancel) void {
            const s = c.stream;
            self.rx_chain = null;
            self.chainEnded(now);
            self.t.?.abortTransfer() catch |e| {
                self.cmdError("AbortTransfer", e);
                // The app sends no 0x85 when its abort fails (@0x5034..0x503e; gate P3 r2 W2-7).
                self.dropCancel(s);
                return;
            };
            c.aborted = true;
            self.log(.warn, "file job: canceling the received stream {d}", .{s});
        }

        /// A peer stream ended (last packet, [0x04] == 0, a failed read, or our abort): traffic
        /// until now (R3: a long read loop must not leave a stale stamp behind and set off 0xC3s).
        fn chainEnded(self: *Self, now: u64) void {
            if (!self.connected) return;
            self.alive_time = @max(self.alive_time, self.freshNow(now));
        }

        fn freshNow(self: *const Self, now: u64) u64 {
            const c = self.clock orelse return now;
            return @max(now, c.now());
        }

        /// `HidPiggyback`: our job's next packet goes out later in this step (`aliveProc` ->
        /// `jobWork`), and its type 0 carries the stream's report, so no type 2 goes before it. If the
        /// packet does not go after all (a rate wait, data not read yet), the report goes as type 2 in
        /// the next step.
        fn jobPacketDue(self: *const Self, now: u64) bool {
            return self.settings.hid_piggyback and self.connected and self.ownStreamMidChain() and self.tx == null and
                self.rx_chain == null and now >= self.job_next_at;
        }

        /// Our job stream is active: its last packet announced a next one.
        fn ownStreamMidChain(self: *const Self) bool {
            const j = self.job_out orelse return false;
            return self.connected and j.active and j.stream != 0 and j.paused_since == null and j.resend_backup == 0;
        }

        /// Something other than our job packets waits for a transmit of its own.
        fn othersWaiting(self: *const Self) bool {
            return self.cross_req == .pending or self.n_acks > 0 or self.clip_req == .pending or self.clip_send != null or
                self.orien_pending or self.pace_resume != null or self.n_cancels > 0 or self.announce_req == .pending or
                self.paste_req == .pending or self.km_req == .pending or self.switch_req == .pending;
        }

        /// S3: our job stream is active and its next packet goes within the busy poll interval (back
        /// to back, or a short FileRateLimit wait): no GetState in between. Anything else of ours
        /// that needs a grant (tx), a packet not taken, a backup resend or a longer wait polls again.
        fn ownStreamBusy(self: *const Self, now: u64) bool {
            if (self.timing.poll_during_own_stream) return false;
            const j = self.job_out orelse return false;
            return self.connected and j.active and j.stream != 0 and j.paused_since == null and j.resend_backup == 0 and
                self.tx == null and !self.hid_pending and self.job_next_at <= now + self.timing.poll_busy;
        }

        fn nextWake(self: *const Self, now: u64) u64 {
            if (self.t == null or self.lost) return now + timing.session_idle_tick_ms;
            var w: u64 = switch (self.phase) {
                .idle => now + timing.session_idle_tick_ms,
                .inquiry, .init_switch, .init_flush => self.deadline,
                // S3: a poll left out stays due; the next job packet sets the time.
                .running => if (self.ownStreamBusy(now)) @max(self.job_next_at, now) else self.next_poll,
            };
            // Mid-way through a peer stream: its next packet is read at once.
            if (self.phase == .running and self.rx_chain != null) return now;
            if (self.phase == .running) {
                if (self.tx) |tx| w = @min(w, tx.deadline);
                if (self.tx) |tx| if (tx.retry_cmd_at) |at| {
                    w = @min(w, at);
                };
                // AliveProc runs every 100 ms.
                w = @min(w, now + self.timing.connect_gap);
                if (self.reinit_switch_at) |r| w = @min(w, r);
                if (self.hid_req == .pending) w = @min(w, self.hid_next_at);
                if (self.cad_pos != null) w = @min(w, self.hid_next_at);
                if (self.clip_send != null and self.tx == null) w = @min(w, self.clip_next_at);
                if (self.pace_resume_at) |at| if (self.tx == null and self.pace_resume != null) {
                    w = @min(w, at);
                };
                if (self.job_out) |j| {
                    if (j.paused_since) |p| {
                        w = @min(w, p + self.timing.job_retry * self.timing.job_tries);
                    } else if (self.tx == null) w = @min(w, self.job_next_at);
                }
                if (self.stream) |s| if (s.pending(s.ctx) or self.stream_carry != null) {
                    w = @min(w, self.hid_next_at);
                };
            }
            return @max(w, now);
        }

        // ---- startup -------------------------------------------------------------------

        fn doInquiry(self: *Self, now: u64) void {
            const t = self.t.?;
            const r = t.inquiry() catch |e| {
                self.cmdError("INQUIRY", e);
                self.deadline = now + self.timing.inquiry_retry;
                if (self.lost) return;
                const since = self.inquiry_failing_since orelse now;
                self.inquiry_failing_since = since;
                if (!self.unresponsive and now -| since >= self.timing.inquiry_stuck_ms) {
                    self.unresponsive = true;
                    self.log(.warn, "device: the bridge has not answered INQUIRY for {d} s (Bulk-Only resets did not help); it needs a replug: unplug the bridge's cable from this PC for 5 s and plug it in again (docs/known-issues.md \"Bridge does not answer\")", .{(now - since) / std.time.ms_per_s});
                }
                return;
            };
            self.inquiry_failing_since = null;
            self.unresponsive = false;
            @memcpy(&self.inquiry_buf, &r.buf);
            self.inquiry_len = r.len;
            const info = r.info();
            self.role = info.role;
            // `checkFwContent` @0xa299: "GENE" and byte 0x2f == 2, else ConnectError |= 1.
            // A new INQUIRY starts a new device session: the peer-version bit is cleared too.
            self.connect_error = if (info.matchesApp() and info.gene_offset.? == protocol.InquiryInfo.vendor_tag_offset) 0 else protocol.connect_error_device;
            self.push(.{ .device_opened = .{ .role = self.role } });
            self.log(.info, "device: INQUIRY {d} bytes, role {c}, check {s}", .{
                r.len, if (self.role) |ro| ro.letter() else '?', if (self.connect_error == 0) "ok" else "FAILED (MisMatch)",
            });
            if (self.connect_error & protocol.connect_error_device != 0) {
                self.rejected = true;
                self.release = true;
                self.phase = .idle;
                self.log(.err, "device: INQUIRY check failed (\"GENE\" at 0x28 and byte 0x2f == 2 required): no further commands; released until it re-enumerates", .{});
                return;
            }
            if (!self.started_once) {
                self.started_once = true;
                self.phase = .init_switch;
                self.deadline = now + self.timing.init_switch_delay;
            } else {
                // Re-appearance: polling and AliveProc continue; SwitchUFP(1) after 10 s.
                self.phase = .running;
                self.next_poll = now;
                self.alive_time = now;
                self.reinit_switch_at = now + self.timing.reinit_switch_delay;
                // A press that went out before the device was lost: release it first.
                if (self.hid_held.any() and !(self.hid_req == .pending and self.hid_aborting)) self.abortHid(error.DeviceLost);
                self.queueAllUp();
            }
        }

        // ---- AliveProc + the work that waits for the device to be free ----------------

        fn aliveProc(self: *Self, now: u64) void {
            if (self.phase != .running or self.lost) return;
            // Connected: 13 s without traffic -> disconnected (@0x47e9).
            if (self.connected and now -| self.alive_time >= self.timing.alive_timeout) {
                self.log(.warn, "link: no traffic for {d} ms, disconnected", .{now -| self.alive_time});
                self.linkDown();
            }
            if (self.tx != null) return;
            // Our job stream is mid-chain (the last packet announced the next): the receiver sits in
            // its read for that packet, so a SendCmd of ours now gets no grant and both sides time
            // out (2gb-run2: a 0x50 mid-stream dropped the link and stalled the receiver's HID for
            // 5.5 s). Everything else waits until the stream stops: the receiver's pause (about
            // every 0.4 s), a failed type 0, or the job's end.
            if (self.ownStreamMidChain()) {
                if (self.othersWaiting()) self.counters.deferred_mid_chain += 1;
                return self.jobWork(now);
            }
            if (self.clip_send != null) {
                if (!self.connected) {
                    self.clip_send = null;
                    if (self.clip_req == .pending) self.finishClip(error.NotLinked);
                } else {
                    if (now >= self.clip_next_at) self.clipStep(now);
                    return;
                }
            }
            // Ownership is free: user and delayed commands first (they wait on the same lock).
            if (self.km_req == .pending) {
                self.doKmRequest();
                if (self.lost) return;
            }
            if (self.switch_req == .pending) {
                self.counters.switches += 1;
                self.cmdSwitchUfp(.invoke) catch |e| {
                    self.finishSwitch(e);
                    return;
                };
                self.finishSwitch(null);
                self.push(.switch_sent);
                return;
            }
            if (self.reinit_switch_at) |r| if (now >= r) {
                self.reinit_switch_at = null;
                self.cmdSwitchUfp(.init) catch return;
            };
            if (self.answer_disconnect) {
                self.answer_disconnect = false;
                self.startTx(.disconnect, now);
                return;
            }
            if (self.stopping) {
                if (self.hid_req != .pending) self.stop_done = true;
                return;
            }
            if (self.cross_req == .pending) {
                if (!self.connected) {
                    self.finishCross(error.NotLinked);
                } else {
                    self.startTx(.mouse_cross, now);
                    return;
                }
            }
            if (self.connected and self.n_acks > 0) {
                self.startTx(.ack, now);
                return;
            }
            if (self.clip_req == .pending) {
                if (!self.connected) {
                    self.finishClip(error.NotLinked);
                } else {
                    self.startTx(.clipboard, now);
                    return;
                }
            }
            if (self.connected and self.orien_pending) {
                self.orien_pending = false;
                self.startTx(.chg_orien, now);
                return;
            }
            // Receiver pacing (R5): the paused job's 0x85 code 0, now that its stream has ended
            // (`ReceiveFileData` @0x4c6f..0x4cd4). Packets queued above (0x50, acks, clipboard,
            // 0x53) used the pause first. Before a cancel of another stream: the code 0 answers the
            // pause's type 5, the cancel brings its own.
            if (self.pace_resume) |s| {
                if (!self.connected or self.job_in != s) {
                    self.pace_resume = null;
                    self.pace_resume_at = null;
                } else if (self.sinkBacklog(.draining)) {
                    // The writer's ring is not half free yet: the code 0 waits, as the app's waits
                    // for its drained ring (@0x543e..0x5473). The writer's eventfd wakes the loop
                    // when it is (and AliveProc runs every 100 ms anyway).
                    self.pace_resume_at = null;
                } else {
                    // FileRateLimit: the code 0 waits until the receive bucket is half full again
                    // (100 ms worth; at least the next packet), like the app's wait for a drained
                    // writer ring (@0x543e..0x5473). More than the next packet needs keeps the pauses
                    // few; the bucket keeps filling while the sender comes back (its grant, the
                    // backup), so that time is not lost (`newRxBucket`).
                    const w = if (self.rxLimited()) self.rx_bucket.waitMs(now, @max(@as(u64, @intCast(self.rx_bucket.depth)) / 2, self.pace_need)) else 0;
                    if (w == 0) {
                        self.pace_resume_at = null;
                        self.startTx(.job_resume, now);
                        return;
                    }
                    self.pace_resume_at = now + w;
                }
            }
            // While a paused job waits for its code 0, the code 2 of another stream's cancel waits
            // too: it would use up the pause's code 0 (gate P3 r8 G8-P2). If that stream is still
            // coming in, its type 5 has ended it already (`abortIncoming`): unlike the app, whose
            // `GlAbortTransfer` returns at TransferStop (@0x196d9) and whose receive thread reads
            // the stream on, nothing of ours goes out while a stream is mid-way, so following it
            // would hold the code 0 for as long as it streams (gate P3 r9 G9-P1).
            if (self.n_cancels > 0 and self.pace_resume == null) {
                const c = &self.cancels[0];
                if (!self.connected) {
                    self.clearCancel();
                } else {
                    // `PauseFileStream` @0x4fa2 / `MAC_pasteJobCancelHandle` @0x151c5: abort the
                    // packet on its way, then 0x85 code 2.
                    // The app sends no 0x85 when its abort fails (@0x5034..0x503e; gate P3 r2 W2-7).
                    // Done already when it ended the stream we were reading (`abortIncoming`).
                    if (!c.aborted) {
                        self.t.?.abortTransfer() catch |e| {
                            self.cmdError("AbortTransfer", e);
                            self.dropCancel(c.stream);
                            return;
                        };
                        c.aborted = true;
                        self.log(.warn, "file job: canceling the received stream {d}", .{c.stream});
                    }
                    self.startTx(.job_cancel, now);
                    return;
                }
            }
            if (self.announce_req == .pending) {
                if (!self.connected) {
                    self.announce_req = .failed;
                    self.announce_err = error.NotLinked;
                } else return self.startTx(.clip_files, now);
            }
            if (self.paste_req == .pending) {
                if (!self.connected) {
                    // Kept across a relink (filetest-1 bug 3): a failed SendCmd drops the link for
                    // a moment; the 0x42 goes out once Connected again, else fails after a while.
                    const until = self.paste_relink_until orelse blk: {
                        self.paste_relink_until = now + paste_relink_ms;
                        break :blk now + paste_relink_ms;
                    };
                    if (now >= until) {
                        self.paste_relink_until = null;
                        self.paste_req = .failed;
                        self.paste_err = error.NotLinked;
                    }
                } else {
                    self.paste_relink_until = null;
                    return self.startTx(.paste_files, now);
                }
            }
            if (self.job_out != null) {
                self.jobWork(now);
                if (self.tx != null or self.lost) return;
            }
            if (self.answer_connect) {
                self.answer_connect = false;
                self.startTx(.connect, now);
                return;
            }
            if (self.role != .master) return;
            if (!self.connected) {
                if (self.connect_error != 0) return;
                if (now < self.last_tx_end + self.timing.connect_gap) return;
                self.startTx(.connect, now);
            } else if (now -| self.alive_time >= self.timing.alive_idle) {
                self.startTx(.alive, now);
            }
        }

        fn doKmRequest(self: *Self) void {
            const t = self.t.?;
            const saved = t.policy;
            if (self.km_req_extended) t.policy.extended_km_keys = true;
            defer t.policy = saved;
            self.sendKmKey(self.km_req_key) catch |e| {
                self.finishKm(e);
                return;
            };
            self.km_last = self.km_req_key.index();
            if (self.km_req_extended) self.km_extended_override = true;
            self.settings.km_key = self.km_req_key;
            self.finishKm(null);
        }

        fn finishSwitch(self: *Self, e: ?anyerror) void {
            self.switch_req = if (e == null) .sent else .failed;
            self.switch_err = e;
        }

        fn finishKm(self: *Self, e: ?anyerror) void {
            self.km_req = if (e == null) .sent else .failed;
            self.km_err = e;
        }

        // ---- transmit ------------------------------------------------------------------

        /// `GlTransmitPacket` step 2: SendCmd(0x10), then wait up to 4 s for GetState bit 7.
        fn startTx(self: *Self, kind: TxKind, now: u64) void {
            // While disconnected only 0xC1 and 0xC2 may be sent (@0x188c1).
            if (!self.connected and (kind == .alive or kind == .mouse_cross or kind == .chg_orien or kind == .ack or kind == .clipboard or kind == .clip_files or kind == .paste_files or kind == .job or kind == .job_cancel or kind == .job_resume)) return;
            self.tx = .{ .kind = kind, .deadline = now + self.timing.grant_timeout, .send_cmds = 0 };
            self.issueSendCmd(now);
        }

        fn issueSendCmd(self: *Self, now: u64) void {
            const t = self.t.?;
            self.grant = false;
            self.counters.send_cmds += 1;
            self.tx.?.send_cmds += 1;
            self.tx.?.deadline = now + self.timing.grant_timeout;
            t.sendCmd() catch |e| {
                self.cmdError("SendCmd", e);
                if (self.lost) return;
                // A failed CSW is tried again 100 ms later, up to 3 tries; the link stays. Ours,
                // not app-evidenced (G6-W1: the app's `== 2` retry is dead code).
                if (e == error.CommandFailed and self.tx.?.cmd_fails + 1 < send_cmd_tries) {
                    self.tx.?.cmd_fails += 1;
                    self.tx.?.retry_cmd_at = now + send_cmd_retry_ms;
                    self.counters.send_cmd_retries += 1;
                    return;
                }
                self.txFailed(now);
            };
        }

        /// SendCmd failure path in `GlTransmitPacket` @0x18b9d: disconnected, FlushCmdReq.
        fn txFailed(self: *Self, now: u64) void {
            const tx = self.tx orelse return;
            self.tx = null;
            self.grant = false;
            self.last_tx_end = now;
            self.linkDown();
            self.cmdFlush() catch {};
            // A HID sequence still releasing keeps the stop open (aliveProc completes it later).
            if (tx.kind == .disconnect and self.stopping and self.hid_req != .pending) self.stop_done = true;
            if (tx.kind == .mouse_cross) self.finishCross(error.NoGrant);
            if (tx.kind == .clipboard and self.clip_req == .pending) self.finishClip(error.NoGrant);
            switch (tx.kind) {
                .job => self.finishJob(error.NoGrant),
                // The 0x42 never went out: it stays queued and is sent after the relink.
                .paste_files => {},
                .clip_files => if (self.announce_req == .pending) {
                    self.announce_req = .failed;
                    self.announce_err = error.NoGrant;
                },
                .job_cancel => self.clearCancel(),
                .job_resume => {
                    self.pace_resume = null;
                    self.pace_resume_at = null;
                },
                else => {},
            }
        }

        /// Grant arrived: type 0 with the packet (`GlTransmitPacket` @0x18aa5).
        fn transmitGranted(self: *Self, now: u64) void {
            const t = self.t.?;
            var tx = self.tx.?;
            self.grant = false;
            if (tx.kind == .mouse_cross and self.cross_canceled) {
                // Granted, but no longer wanted: close the request instead of sending.
                self.tx = null;
                self.last_tx_end = now;
                self.cross_canceled = false;
                self.finishCross(error.Canceled);
                self.cmdFlush() catch {};
                return;
            }
            if (tx.kind == .paste_files and self.paste_req != .pending) {
                // The 0x42 was given up (the daemon's paste timeout or a cancel) while its SendCmd
                // waited for the grant: close the request instead of sending (gate P3 r6 I2).
                self.tx = null;
                self.last_tx_end = now;
                self.log(.info, "transmit request for 0x42 closed: the paste was canceled", .{});
                self.cmdFlush() catch {};
                return;
            }
            if (tx.kind == .job) return self.jobGranted(now);
            if (tx.kind == .job_resume and (self.pace_resume == null or self.job_in != self.pace_resume)) {
                // The job ended (or was canceled) while waiting for the grant: no code 0.
                self.tx = null;
                self.last_tx_end = now;
                self.pace_resume = null;
                self.cmdFlush() catch {};
                return;
            }
            // Another stream goes out: our job stream is no longer the active one.
            if (self.job_out) |*j| j.active = false;
            const id = self.stream_ids.next();
            const pkt = switch (tx.kind) {
                .connect => packet.dpConnect(id, .{ .clipboard = self.clipboard, .arrangement = self.arrangement }),
                .alive => packet.dpAlive(id),
                .disconnect => packet.dpDisconnect(id),
                .mouse_cross => packet.mouseCross(id, self.cross_x, self.cross_y),
                .chg_orien => packet.chgOrien(id, self.arrangement, self.clipboard),
                .ack => packet.ackEndOfStream(id, self.acks[0]),
                .clipboard => packet.clipHeaderFormat(id, self.clip_data.len, @intCast(@min(self.clipChunk(), self.clip_data.len)), self.clip_format),
                .clip_files => packet.clipFiles(id),
                .paste_files => packet.pasteFiles(id),
                .job_cancel => packet.response(id, packet.resp_cancel, self.heldCancel() orelse 0),
                .job_resume => packet.response(id, packet.resp_resume, self.pace_resume.?),
                .job => unreachable,
            };
            t.transmitPacket(&pkt) catch |e| {
                self.cmdError("transmit", e);
                if (tx.kind == .mouse_cross and self.cross_req == .pending) self.finishCross(e);
                if (!self.lost) self.txFailed(now);
                return;
            };
            _ = &tx;
            self.counters.packets_out += 1;
            self.tx = null;
            self.last_tx_end = now;
            self.log(.debug, "sent 0x{x:0>2} (stream {d})", .{ @intFromEnum(tx.kind.ty()), id });
            switch (tx.kind) {
                // A successful 0xC1/0xC3 resets the alive timer (@0x18e9a..0x18eab).
                .connect => {
                    self.alive_time = now;
                    // `SendDpConnect` @0x16f2d: queue HID report 00 01 00.. (piggyback).
                    self.hid_pending = true;
                    self.next_poll = now;
                },
                .alive => self.alive_time = now,
                // A successful 0xC2 sets disconnected (@0x18eb3).
                .disconnect => {
                    self.linkDown();
                    if (self.stopping and self.hid_req != .pending) self.stop_done = true;
                },
                .mouse_cross => {
                    self.counters.cross_out += 1;
                    self.finishCross(null);
                },
                .chg_orien => self.counters.orien_out += 1,
                .clipboard => {
                    self.counters.clip_out += 1;
                    // The data packets follow in the open stream, one per step (`clipStep`).
                    self.clip_send = .{ .stream = id };
                    self.clipStep(now);
                },
                .clip_files => self.announce_req = .sent,
                .paste_files => {
                    self.paste_req = .sent;
                    self.counters.paste_out += 1;
                },
                .job_cancel => if (self.heldCancel()) |c| self.dropCancel(c),
                .job_resume => {
                    self.counters.code0_sent += 1;
                    self.pace_resume = null;
                },
                .job => unreachable,
                .ack => {
                    self.counters.acks_out += 1;
                    std.mem.copyForwards(u32, self.acks[0 .. self.n_acks - 1], self.acks[1..self.n_acks]);
                    self.n_acks -= 1;
                },
            }
        }

        // ---- polling and receive -------------------------------------------------------

        /// One `ReceiveCmdProc` iteration (@0x183d5..0x18533).
        fn poll(self: *Self, now: u64) void {
            const t = self.t.?;
            const with_hid = self.hid_pending;
            const st = (if (with_hid) t.getStateHid() else t.getState()) catch |e| {
                self.cmdError("GetState", e);
                self.next_poll = now + self.timing.poll_after_failure;
                return;
            };
            if (with_hid) self.hid_pending = false;
            self.counters.get_state += 1;
            self.last_state = st.raw;
            if (st.leds() != self.leds) {
                self.leds = st.leds();
                self.push(.{ .leds = self.leds });
            }
            if (st.grantSend()) {
                // SetRcvCmdInterval(10), SetGrantSend(1), signal the waiting transmit.
                self.poll_interval = self.timing.poll_busy;
                self.quiet_polls = 0;
                self.counters.grants += 1;
                self.grant = true;
                if (self.tx != null) self.transmitGranted(now);
            } else if (st.peerData()) {
                self.poll_interval = self.timing.poll_busy;
                self.quiet_polls = 0;
                self.chain_got = false;
                const got = self.receive(now);
                if (self.lost) return;
                if (self.rx_chain != null) {
                    // A stream still going on: the woken transmit waits for its end (R3).
                    self.chain_got = got;
                } else self.wokenByData(now, got);
            } else if (self.poll_interval < self.timing.poll_idle) {
                self.quiet_polls += 1;
                if (self.quiet_polls > self.timing.busy_polls) self.poll_interval = self.timing.poll_idle;
            }
            if (self.lost) return;
            self.next_poll = if (self.hid_pending) now else now + self.poll_interval;
        }

        /// The waiting transmit was woken without a grant (@0x187c7..0x187e9):
        /// (!Connected && DataReceived) fails it, otherwise SendCmd is issued again.
        fn wokenByData(self: *Self, now: u64, got: bool) void {
            const tx = self.tx orelse return;
            if (!self.connected and got) {
                self.log(.warn, "transmit request dropped: data from the peer while not linked", .{});
                self.txFailed(now);
            } else if (tx.send_cmds < self.timing.max_send_cmds) {
                self.issueSendCmd(now);
            } else {
                self.txFailed(now);
            }
        }

        /// `ReceiveData` @0x18f6c. Returns true when `SetDataReceived(1)` would be set.
        /// The first read is 0x800 (@0x18fd0); inside a stream it reads exactly [0x04] next
        /// (@0x191ed..0x19210) until the last packet, [0x04] == 0 or a failed read (@0x1906e). A
        /// stream still going on after `rx_rounds` packets is kept in `rx_chain` and read on in the
        /// very next step (R1).
        fn receive(self: *Self, now: u64) bool {
            const t = self.t.?;
            var len: u32 = self.rx_chain orelse packet.min_len;
            var chained = self.rx_chain != null;
            self.rx_chain = null;
            var rounds: usize = 0;
            var data_received = false;
            while (rounds < self.timing.rx_rounds) : (rounds += 1) {
                if (len > self.rx_buf.len) {
                    self.log(.warn, "peer stream packet of {d} bytes is larger than the receive buffer; dropped", .{len});
                    self.counters.dropped += 1;
                    if (chained) self.chainEnded(now);
                    return data_received;
                }
                const buf = self.rx_buf[0..len];
                const n = t.receiveData(buf) catch |e| {
                    self.cmdError("ReceiveData", e);
                    // A failed read ends the stream: the next read starts at 0x800 (R2; the
                    // filetest-1 wedge read the old long length against the peer's next 0x84).
                    if (chained) self.chainEnded(now);
                    return data_received;
                };
                if (n < packet.header_len) {
                    self.counters.errors += 1;
                    self.log(.warn, "ReceiveData: short read ({d} bytes)", .{n});
                    if (chained) self.chainEnded(now);
                    return data_received;
                }
                self.counters.packets_in += 1;
                const h = packet.parseHeader(buf).?;
                const was_linked = self.connected;
                if (self.handlePacket(buf[0..n], h, now)) data_received = true;
                // While unlinked everything but 0xC1 is dropped and ReceiveData leaves its loop
                // (@0x190af -> @0x1960a): the rest of that stream is not read here.
                if (!was_linked and h.ty != .dp_connect) return data_received;
                if (self.lost) return data_received;
                if (h.next_size == 0 or h.last() or !packet.validReadLength(h.next_size)) {
                    if (chained) self.chainEnded(now);
                    return data_received;
                }
                // A job we cancel or refuse: type 5 ends its stream here (`ReceiveData` checks
                // TransferAbort before each read, @0x18fea).
                if (self.cancelFor(h.stream_id)) |c| if (!c.aborted) {
                    self.abortIncoming(now, c);
                    return data_received;
                };
                // Receiver pacing (R5, `GlReceiveAndWriteFile` @0x536b..0x54ae): the job's next
                // packet is a 0x88 and the time is up: type 5 ends the stream here (the one thing of
                // ours that goes out mid-stream); the 0x85 code 0 follows once it has ended.
                if (self.paceDue(h.stream_id, now)) |why| {
                    if (self.pauseIncoming(now, why, h.next_size)) return data_received;
                }
                len = h.next_size;
                chained = true;
                self.rx_chain_stream = h.stream_id;
                if (self.reportDue(now)) break;
            }
            // Left on purpose (the loop breathes); the next step reads on at this length.
            self.rx_chain = len;
            return data_received;
        }

        /// `HidPiggyback` while forwarding: a report slot is due. The read loop then leaves the peer
        /// stream and the next step reads on (`rx_chain`, no GetState in between, as after
        /// `rx_rounds`), so the daemon reads new input first and the next read carries it. Without
        /// this the reads would carry only the input that came before the loop.
        fn reportDue(self: *const Self, now: u64) bool {
            if (!self.settings.hid_piggyback or self.stream == null) return false;
            return self.freshNow(now) >= self.hid_next_at;
        }

        fn handlePacket(self: *Self, buf: []const u8, h: packet.Header, now: u64) bool {
            if (!self.connected) {
                // @0x19081..0x190af: 0xC3 while disconnected -> answer 0xC2; drop all but 0xC1.
                if (h.ty == .dp_alive) {
                    self.log(.info, "received 0xC3 while not linked: answering 0xC2", .{});
                    self.answer_disconnect = true;
                }
                if (h.ty != .dp_connect) {
                    self.counters.dropped += 1;
                    return false;
                }
            }
            // `CommandStartTime` (R5): every command packet sets it (@0x19405..0x19415; 0x50 and
            // 0xC3 are handled before, @0x190c8..0x1912c, and a duplicate is dropped before,
            // @0x1922f).
            if (@intFromEnum(h.ty) & packet.type_bit_command != 0 and h.ty != .mouse_cross and h.ty != .dp_alive and !self.jobSeqBehind(h))
                self.pace_start = self.freshNow(now);
            // End of a sequenced stream: acknowledge it with 0x85 code 4 (@0x19154..0x191d3).
            if (h.flags & (packet.flag_last | packet.flag_sequenced) == (packet.flag_last | packet.flag_sequenced) and h.stream_id != 0) {
                if (self.n_acks < self.acks.len) {
                    self.acks[self.n_acks] = h.stream_id;
                    self.n_acks += 1;
                } else self.log(.warn, "end-of-stream acks: queue full, stream {d} not acknowledged", .{h.stream_id});
            }
            switch (h.ty) {
                .dp_alive => {
                    self.alive_time = now;
                    return false;
                },
                .dp_connect => {
                    self.alive_time = now;
                    // @0x192db..0x193c4: MaxPacketSize, SetConnected(1).
                    self.connected = true;
                    self.onDpConnect(buf);
                    return true;
                },
                .dp_disconnect => {
                    self.log(.info, "peer sent 0xC2: disconnected", .{});
                    self.linkDown();
                    return true;
                },
                // `ReceiveDpChgOrien` @0x1709a: arrangement = mirror([0x10] - 1), clipboard = [0x11] bit 0.
                // `ReceiveDpClipboard` @0x17844 + the stream's 0x88 packets.
                .clipboard => {
                    self.alive_time = now;
                    const ch = packet.parseClipHeader(buf) orelse return false;
                    // Format 1: the peer has files to paste (`CopyFileUrlToPasteboard` @0x79b4,
                    // not gated by clipboard sharing).
                    if (ch.format == packet.clip_format_files) {
                        self.log(.debug, "the other PC offers files (0x41 format 1)", .{});
                        self.push(.files_offered);
                        return true;
                    }
                    self.counters.clip_in += 1;
                    if (self.clip_sink) |s| s.begin(s.ctx, h.stream_id, ch.format, ch.total);
                    return true;
                },
                .data => {
                    self.alive_time = now;
                    if (self.jobPacket(buf, h, now)) return true;
                    if (self.pace_start == null) self.pace_start = self.freshNow(now);
                    const d = packet.dataPayload(buf) orelse return false;
                    if (self.clip_sink) |s| s.data(s.ctx, h.stream_id, d, h.last());
                    return true;
                },
                .chg_orien => {
                    self.alive_time = now;
                    const o = packet.parseChgOrien(buf) orelse return false;
                    self.counters.orien_in += 1;
                    const mirror = [_]u32{ 1, 0, 3, 2 };
                    if (o.arrangement_byte >= 1 and o.arrangement_byte <= 4) self.arrangement = mirror[o.arrangement_byte - 1];
                    self.clipboard = o.clipboard;
                    self.log(.info, "peer changed the arrangement / clipboard (0x53): arrangement {d}, clipboard {s}", .{ self.arrangement, if (self.clipboard) "on" else "off" });
                    self.push(.{ .chg_orien = .{ .arrangement = self.arrangement, .clipboard = self.clipboard } });
                    return false;
                },
                .response => {
                    self.alive_time = now;
                    self.counters.acks_in += 1;
                    if (packet.parseResponse(buf)) |r| if (r.code != packet.resp_end_of_stream)
                        self.log(.debug, "peer response code {d} for stream {d}", .{ r.code, r.target });
                    if (packet.parseResponse(buf)) |r| if (r.code != packet.resp_end_of_stream) {
                        if (self.job_out) |j| if (j.stream != 0 and j.stream == r.target) self.jobResponse(r.code, now);
                    };
                    return false;
                },
                // `ReceiveCtrlAltDel` @0x17bde (dispatched while connected): type Ctrl+Alt+Delete to
                // the peer. One sequence at a time; another 0x52 meanwhile is dropped (the app's
                // 7-slot HID ring would drop most of it too).
                .ctrl_alt_del => {
                    self.alive_time = now;
                    self.counters.cad_in += 1;
                    // Off unless allowed (`AllowPeerCtrlAltDel`, gate P3 W-3), never while stopping,
                    // and at most one sequence per `cad_gap_ms`.
                    if (!self.settings.allow_peer_cad or self.stopping) {
                        // One log line per `cad_gap_ms` (gate P3 r2 D2-2).
                        if (self.cad_log_at == null or now -| self.cad_log_at.? >= cad_gap_ms) {
                            self.cad_log_at = now;
                            self.log(.warn, "peer asked for Ctrl+Alt+Delete (0x52): ignored ({s})", .{if (self.stopping) "stopping" else "AllowPeerCtrlAltDel=0"});
                        }
                        return false;
                    }
                    if (self.cad_last) |l| if (now -| l < cad_gap_ms) return false;
                    if (self.cad_pos == null) {
                        self.cad_last = now;
                        self.cad_pos = 0;
                        self.log(.info, "peer asked for Ctrl+Alt+Delete (0x52): typing it to the peer through the bridge", .{});
                        self.push(.ctrl_alt_del);
                    }
                    return false;
                },
                // `ReceiveDpPasteFiles` @0x17ada: the peer pastes our offered files.
                .paste_files => {
                    self.alive_time = now;
                    self.counters.paste_in += 1;
                    self.log(.debug, "the other PC asks for our files (0x42)", .{});
                    self.push(.paste_requested);
                    return false;
                },
                // `ReceiveDpSendFiles` @0x17aee: a job; accepted only for our own 0x42.
                .send_files => {
                    self.alive_time = now;
                    // The app never sends StreamId 0 (gate P3 r2 W2-6): malformed, dropped.
                    if (h.stream_id == 0) {
                        self.counters.dropped += 1;
                        return true;
                    }
                    // The 0x44 of the job we receive, again: the sender's backup resent (dropped as a
                    // duplicate, R4); anything else on that stream ends the job.
                    if (self.job_in) |s| if (s == h.stream_id) {
                        if (self.jobSeqOk(h)) {
                            self.log(.warn, "file job: a second 0x44 on stream {d}; canceling the job", .{s});
                            self.cancelIncomingWith(error.PeerError);
                        }
                        return true;
                    };
                    // A refused or canceled job's 0x44 resent: still refused.
                    if (self.isRefused(h.stream_id)) return true;
                    const ok = self.job_in == null and self.job_sink != null and
                        self.job_sink.?.begin(self.job_sink.?.ctx, h.stream_id, buf);
                    if (ok) {
                        self.job_in = h.stream_id;
                        self.job_rx_seq = nextSeq(h.tx_seq);
                        self.job_file_left = 0;
                        self.pace_resume = null;
                        self.pace_resume_at = null;
                        self.rx_bucket = self.newRxBucket();
                        self.paste_req = .idle;
                        self.counters.jobs_in += 1;
                        self.log(.info, "file job: receiving stream {d}", .{h.stream_id});
                    } else {
                        self.counters.jobs_refused += 1;
                        self.log(.warn, "file job: refused stream {d} (no paste of ours is waiting for it)", .{h.stream_id});
                        self.refuseJob(h.stream_id);
                    }
                    return true;
                },
                .folder_info, .file_info, .file_end => {
                    self.alive_time = now;
                    if (!self.jobPacket(buf, h, now)) self.counters.dropped += 1;
                    return true;
                },
                // A longer packet of a stream follows; `receive` reads its length next.
                .stream_announce => {
                    self.alive_time = now;
                    return true;
                },
                // `ReceiveData` @0x190c8: 0x50 goes to `RcvMouseCrossThread` (no sequence check).
                .mouse_cross => {
                    self.alive_time = now;
                    const c = packet.parseMouseCross(buf) orelse return false;
                    self.counters.cross_in += 1;
                    self.push(.{ .mouse_cross = c });
                    return false;
                },
                else => {
                    self.counters.dropped += 1;
                    self.log(.debug, "dropped peer packet type 0x{x:0>2} ({d} bytes): not handled in phase 2", .{ @intFromEnum(h.ty), buf.len });
                    return true;
                },
            }
        }

        /// A packet of the job we receive (to the sink) or refused (dropped). False: not a job's.
        fn jobPacket(self: *Self, buf: []const u8, h: packet.Header, now: u64) bool {
            if (h.stream_id == 0) return false;
            if (self.job_in == h.stream_id) {
                if (!self.jobSeqOk(h)) return true;
                self.counters.job_packets_in += 1;
                // R5: `CommandStartTime`, while unset, from the first 0x86..0x88 (@0x19582..0x195ac);
                // what the job's next packet is (a 0x88 while the file has data left).
                if (self.pace_start == null and h.ty != .file_end) self.pace_start = self.freshNow(now);
                switch (h.ty) {
                    .file_info => self.job_file_left = if (buf.len >= file_size_end) std.mem.readInt(u64, buf[packet.file_info_size_offset..file_size_end], .little) else 0,
                    .data => {
                        self.job_file_left -|= if (packet.dataPayload(buf)) |d| d.len else self.job_file_left;
                        // FileRateLimit: the bytes written count against the receive bucket.
                        if (dataBytes(buf)) |n| self.rx_bucket.take(self.freshNow(now), n);
                    },
                    else => self.job_file_left = 0,
                }
                if (self.job_sink) |s| s.packet(s.ctx, h.stream_id, buf);
                if (h.last()) {
                    self.job_in = null;
                    self.push(.{ .job_end = .{ .incoming = true, .err = if (h.ty == .file_end) null else error.PeerCanceled } });
                }
                return true;
            }
            if (self.isRefused(h.stream_id)) {
                if (h.last()) self.unrefuse(h.stream_id);
                return true;
            }
            return false;
        }

        /// The TxSeq check of the job we receive (R4, `ReceiveData` @0x1922f..0x1924c): a packet with
        /// (int8)(TxSeq - expected) < 0 is a duplicate (the sender resent its backup after an 0x85
        /// code 0) and is dropped; its [0x04] is still followed. Delivered: expected = TxSeq + 1
        /// (255 -> 1). A gap means packets are missing: unlike the app (it accepts gaps), the job
        /// is canceled. False: the packet is not delivered.
        /// A sequenced packet of the job we receive with a TxSeq behind the expected one (a duplicate).
        fn jobSeqBehind(self: *const Self, h: packet.Header) bool {
            if (self.job_in != h.stream_id or h.flags & packet.flag_sequenced == 0) return false;
            const d: i8 = @bitCast(h.tx_seq -% self.job_rx_seq);
            return d < 0;
        }

        fn jobSeqOk(self: *Self, h: packet.Header) bool {
            if (h.flags & packet.flag_sequenced == 0) return true;
            const d: i8 = @bitCast(h.tx_seq -% self.job_rx_seq);
            if (d < 0) {
                self.counters.job_dups += 1;
                self.log(.debug, "file job: packet with TxSeq {d} dropped (sent again; {d} expected)", .{ h.tx_seq, self.job_rx_seq });
                return false;
            }
            if (d > 0) {
                self.log(.err, "file job: TxSeq {d} where {d} was expected: packets are missing; canceling the job", .{ h.tx_seq, self.job_rx_seq });
                self.cancelIncomingWith(error.PacketsMissing);
                return false;
            }
            self.job_rx_seq = nextSeq(h.tx_seq);
            return true;
        }

        /// `RecieveDpConnect` @0x17134.
        fn onDpConnect(self: *Self, buf: []const u8) void {
            const c = packet.parseDpConnect(buf) orelse return;
            self.peer = .{ .clipboard = c.clipboard, .arrangement_byte = c.arrangement_byte, .connect_type = c.connect_type, .max_transfer = c.max_transfer };
            const slave = self.role == .slave;
            if (!c.versionsOk()) {
                self.log(.err, "peer DpConnect version 0x{x:0>4}/0x{x:0>4}: MisMatch", .{ c.version_a, c.version_b });
                self.connect_error |= protocol.connect_error_peer;
                if (slave) self.answer_connect = true;
                self.linkDown();
                return;
            }
            // The peer's clipboard setting wins.
            self.clipboard = c.clipboard;
            if (slave) {
                if (c.mirroredArrangement()) |a| self.arrangement = a;
                self.answer_connect = true;
            }
        }

        // ---- status / hotkey -----------------------------------------------------------

        /// `checkStatus` app:0x1000042d5: on every status change, `SetKmkey(key, status == 3)`.
        fn checkStatus(self: *Self) void {
            const code = self.statusCode();
            if (code == self.status_seen) return;
            self.status_seen = code;
            self.push(.{ .link = .{ .status = self.status(), .code = code } });
            self.log(.info, "link: {s} ({d})", .{ self.status().name(), code });
            // No SwitchKmKey to a device that failed the INQUIRY check (the app never uses it).
            if (self.rejected) return;
            const key = self.settings.km_key orelse return; // index 8: nothing is sent
            const enable = code == protocol.LinkCode.connected_master.int();
            // `SetKmkey` app:0x100003c20: skip when neither the key nor the flag changed.
            if (key.index() == self.km_last and enable == self.km_enable_last) return;
            self.km_last = key.index();
            self.km_enable_last = enable;
            if (self.t == null or self.lost) return;
            self.sendKmKey(key) catch {};
        }

        fn sendKmKey(self: *Self, key: protocol.KmKey) transport.Error!void {
            const t = self.t orelse return error.DeviceLost;
            t.setKmKey(key) catch |e| {
                self.cmdError("SwitchKmKey", e);
                return e;
            };
            self.counters.km_keys += 1;
            self.push(.{ .km_key_sent = key });
        }

        fn policy(self: *const Self) protocol.Policy {
            return .{ .extended_km_keys = self.settings.extended_km_keys or self.km_extended_override, .key_rollover = self.settings.key_rollover };
        }

        // ---- commands ------------------------------------------------------------------

        fn cmdSwitchUfp(self: *Self, arg: protocol.SwitchUfpArg) transport.Error!void {
            self.t.?.switchUfp(arg) catch |e| {
                self.cmdError("SwitchUFP", e);
                return e;
            };
        }

        fn cmdFlush(self: *Self) transport.Error!void {
            self.counters.flushes += 1;
            self.t.?.flushCmdReq() catch |e| {
                self.cmdError("FlushCmdReq", e);
                return e;
            };
        }

        /// An owed Reset Recovery that ran at the top of a command (gate P3 r7 I4): count and log it
        /// like the others, and the end of the wait.
        fn noteOwedResets(self: *Self) void {
            const t = self.t orelse return;
            if (!@hasField(T, "owed_resets_run")) return;
            if (t.owed_resets_run == self.counters.owed_resets) return;
            self.counters.owed_resets = t.owed_resets_run;
            self.counters.bot_resets = t.recoveries;
            self.recovery_wait_logged = false;
            self.log(.warn, "Bulk-Only reset recovery sent to the bridge (owed{s}; {d} so far)", .{ if (t.early_resets > self.counters.early_resets) " early, for a key release" else "", t.recoveries });
            self.counters.early_resets = t.early_resets;
        }

        /// One log line per wait for an owed Reset Recovery (polls would repeat it every few ms).
        fn noteRecoveryPending(self: *Self, what: []const u8) void {
            self.counters.recovery_waits += 1;
            if (self.recovery_wait_logged) return;
            self.recovery_wait_logged = true;
            self.log(.warn, "{s}: waiting for the owed Bulk-Only reset recovery (at most one per 10 s); nothing is sent meanwhile", .{what});
        }

        fn cmdError(self: *Self, what: []const u8, e: anyerror) void {
            if (e == error.RecoveryPending) return self.noteRecoveryPending(what);
            self.recovery_wait_logged = false;
            // A Bulk-Only Reset Recovery went to the bridge with this error (it may race a switch;
            // docs/known-issues "bridge vanishes after a switch").
            if (@hasField(T, "recoveries")) if (self.t) |t| if (t.recoveries != self.counters.bot_resets) {
                self.counters.bot_resets = t.recoveries;
                self.log(.warn, "{s}: Bulk-Only reset recovery sent to the bridge (after {s}; {d} so far)", .{ what, if (t.recovery_cause) |c| @errorName(c) else "a protocol error", t.recoveries });
            };
            if (@hasField(T, "resets_skipped")) if (self.t) |t| if (t.resets_skipped != self.counters.resets_skipped) {
                self.counters.resets_skipped = t.resets_skipped;
                self.log(.warn, "{s}: no Bulk-Only reset recovery ({s}; {d} skipped so far)", .{ what, if (t.owed_reset) "owed: nothing is sent until it has run, at most one per 10 s" else "at most one per 10 s", t.resets_skipped });
            };
            switch (e) {
                error.DeviceLost, error.Poisoned => {
                    if (!self.lost) self.log(.info, "{s}: device gone ({s})", .{ what, @errorName(e) });
                    self.lost = true;
                },
                else => {
                    if (isRefusal(e)) {
                        self.counters.refused += 1;
                        self.log(.err, "{s}: REFUSED by the allowlist ({s})", .{ what, @errorName(e) });
                    } else {
                        self.counters.errors += 1;
                        self.log(if (e == error.Timeout) .warn else .err, "{s}: {s}", .{ what, @errorName(e) });
                    }
                },
            }
        }

        fn push(self: *Self, e: Event) void {
            if (self.ev_len == self.events.len) {
                self.ev_head = (self.ev_head + 1) % self.events.len;
                self.ev_len -= 1;
            }
            self.events[(self.ev_head + self.ev_len) % self.events.len] = e;
            self.ev_len += 1;
        }

        fn log(self: *Self, level: logging.Level, comptime fmt: []const u8, args: anytype) void {
            const l = self.logger orelse return;
            var buf: [limits.session_log_line_bytes]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
            l.func(l.ctx, level, msg);
        }
    };
}

/// The file bytes a job packet carries (a 0x88's payload), or null for any other packet.
fn dataBytes(p: []const u8) ?u64 {
    if (p.len < packet.data_offset or p[packet.type_offset] != @intFromEnum(packet.Type.data)) return null;
    return (packet.dataPayload(p) orelse return null).len;
}

/// The slot after a piggybacked report that was due at `due` and went at `at` (`HidPiggyback`): on
/// the `gap` grid, so a report that waited for a command does not push the next one back (reads
/// every 9.8 ms would otherwise carry a report only every other read, about 20 ms apart). The
/// average stays one report per `gap` (`MouseReportMs`); two reports are at least `gap` / 2 apart
/// (the app's own reports go 1..11 ms apart). A report more than `gap` late starts the grid again.
pub fn nextSlot(due: u64, at: u64, gap: u64) u64 {
    if (at -| due >= gap) return at + gap;
    return @max(due + gap, at + gap / 2);
}

test "LinkStatus.parse reads every status name back, and nothing else" {
    for (std.enums.values(LinkStatus)) |st| try std.testing.expectEqual(st, LinkStatus.parse(st.name()).?);
    try std.testing.expectEqual(@as(?LinkStatus, null), LinkStatus.parse("connected"));
}

test "nextSlot: on the grid while on time or a little late, never closer than half a gap, a new grid after a long wait" {
    try std.testing.expectEqual(@as(u64, 110), nextSlot(100, 100, 10));
    try std.testing.expectEqual(@as(u64, 110), nextSlot(100, 104, 10));
    try std.testing.expectEqual(@as(u64, 114), nextSlot(100, 109, 10)); // at least 5 ms after
    try std.testing.expectEqual(@as(u64, 120), nextSlot(100, 110, 10)); // a gap late: a new grid
    try std.testing.expectEqual(@as(u64, 1010), nextSlot(0, 1000, 10));
    // Reads every 9.8 ms (packets of 10 ms worth at the limit): a report on nearly every read, and
    // over a long run one per 10 ms.
    var due: u64 = 0;
    var n: u64 = 0;
    var t: u64 = 0;
    var last: ?u64 = null;
    var worst: u64 = 0;
    while (t < 100_000) : (t += 98) { // in tenths of a ms
        const now = t / 10;
        if (now < due) continue;
        if (last) |l| worst = @max(worst, now - l);
        if (last) |l| try std.testing.expect(now - l >= 5);
        last = now;
        due = nextSlot(due, now, 10);
        n += 1;
    }
    try std.testing.expect(n >= 950 and n <= 1001); // never more than one per 10 ms on average
    try std.testing.expect(worst <= 20);
}

/// The report to send again after `r` rode on a command that failed (`HidPiggyback`), given what
/// was held before it: a copy with motion and wheel zeroed when `r` may have changed a key or button
/// state, else none (a lost motion is not worth a resend).
pub fn stateResend(before: protocol.HidHeld, r: protocol.HidReport) ?protocol.HidReport {
    switch (r[0]) {
        protocol.hid_report_id_keyboard => {
            if (std.mem.allEqual(u8, r[1..], 0) and !before.key) return null;
            return r;
        },
        protocol.hid_report_id_mouse => {
            if (r[1] == 0 and !before.button) return null;
            return protocol.mouseReport(r[1], 0, 0, 0);
        },
        else => return null,
    }
}

pub fn isRefusal(e: anyerror) bool {
    inline for (@typeInfo(@import("gate.zig").Error).error_set.?) |x| {
        if (e == @field(anyerror, x.name)) return true;
    }
    return false;
}

test "stateResend (gate P3 r12 G12-T1): a lost key/button press or release is sent again as a state, motion only never" {
    const none = protocol.HidHeld{};
    const key = protocol.HidHeld{ .key = true };
    const button = protocol.HidHeld{ .button = true };
    // Keyboard: a press always (a state); a release only when a key was held before.
    try std.testing.expectEqual(@as(?protocol.HidReport, protocol.keyReport(0, 4)), stateResend(none, protocol.keyReport(0, 4)));
    try std.testing.expectEqual(@as(?protocol.HidReport, protocol.HidHeld.key_release), stateResend(key, protocol.HidHeld.key_release));
    try std.testing.expectEqual(@as(?protocol.HidReport, null), stateResend(none, protocol.HidHeld.key_release));
    // Mouse: the button state without motion; a release only when a button was held before.
    try std.testing.expectEqual(@as(?protocol.HidReport, protocol.mouseReport(1, 0, 0, 0)), stateResend(none, protocol.mouseReport(1, 2, 30, -4)));
    try std.testing.expectEqual(@as(?protocol.HidReport, protocol.HidHeld.button_release), stateResend(button, protocol.mouseReport(0, 0, 9, 9)));
    try std.testing.expectEqual(@as(?protocol.HidReport, null), stateResend(none, protocol.mouseReport(0, 1, 9, 9)));
    // Anything else: nothing.
    try std.testing.expectEqual(@as(?protocol.HidReport, null), stateResend(key, protocol.hid_report_dp_connect));
}

test "dataBytes (gate P3 r8 G8-M1 S21): only a 0x88's payload counts against the rate bucket" {
    var buf: [0x800]u8 = undefined;
    const chunk = [_]u8{7} ** 16;
    const d = packet.fileData(&buf, 9, 3, &chunk, 0x800, false);
    try std.testing.expectEqual(@as(?u64, 16), dataBytes(d));
    // A file info whose bytes at [0x10..0x14] look like a size: not data.
    const names = [_]u16{ 'a', 'b' };
    const fi = packet.fileInfo(9, 2, 16, .{ .birth = 0, .access = 0, .change = 0 }, &names, 0x800, false);
    try std.testing.expectEqual(@as(?u64, null), dataBytes(&fi));
    try std.testing.expectEqual(@as(?u64, null), dataBytes(d[0..0x10]));
}

test "held cancels (gate P3 r9 G9-P2, I-P1c): a refusal while another stream's code 0 is owed keeps that code 0's wake; canceling the paused job then queues its code 2 behind the held one, without a type 5" {
    const NoBus = struct {};
    var rx: [packet.min_len]u8 = undefined;
    var s = Session(NoBus).init(.{}, &rx);
    s.job_in = 7;
    s.pace_resume = 7;
    s.pace_resume_at = 1234;
    s.refuseJob(9);
    try std.testing.expectEqual(@as(?u64, 1234), s.pace_resume_at);
    try std.testing.expectEqual(@as(?u32, 7), s.pace_resume);
    try std.testing.expectEqual(@as(?u32, 9), s.heldCancel());
    try std.testing.expect(s.isRefused(9));
    s.refuseJob(7);
    try std.testing.expectEqual(@as(?u64, null), s.pace_resume_at);
    try std.testing.expectEqual(@as(?u32, null), s.pace_resume);
    try std.testing.expectEqual(@as(usize, 2), s.n_cancels);
    try std.testing.expectEqual(@as(u32, 9), s.cancels[0].stream);
    try std.testing.expect(!s.cancels[0].aborted);
    try std.testing.expectEqual(@as(u32, 7), s.cancels[1].stream);
    try std.testing.expect(s.cancels[1].aborted);
    try std.testing.expect(s.isRefused(9) and s.isRefused(7));
    s.dropCancel(9);
    try std.testing.expectEqual(@as(?u32, 7), s.heldCancel());
}
