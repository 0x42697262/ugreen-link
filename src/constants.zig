// SPDX-License-Identifier: GPL-3.0-or-later
//! Format versions of everything ugreen-link persists or speaks to another process (guidelines
//! 4.4; docs/cli-spec.md "Versions"). A reader accepts every older version (migrating on read)
//! and refuses a newer one with the fix.

/// `ConfigVersion` in the config file's `[ugreen-link]` section. A file without it is version 0
/// (written before versioning) and reads as version 1 (`config.migrate`).
pub const config_version: u32 = 1;
/// The first line of the restore token file: `ugreen-link-token 1`.
pub const token_version: u32 = 1;
/// The first line of a `daemon --trace` file: `# ugreen-link trace 1 (...)`.
pub const trace_version: u32 = 1;
/// `"socket_protocol"` in every control-socket reply; a CLI talks only to a daemon with the same
/// number (within one number, changes are additive only).
pub const socket_protocol: u32 = 1;
