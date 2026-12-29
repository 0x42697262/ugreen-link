// SPDX-License-Identifier: GPL-3.0-or-later
//! Linux input event codes (linux/input-event-codes.h) that the application logic names: the
//! hotkey keys and the mouse buttons. A standard external format (AGENTS.md E2, D-1): the values
//! are the kernel's.

pub const key_esc: u32 = 1;
pub const key_w: u32 = 17;
pub const key_leftctrl: u32 = 29;
pub const key_a: u32 = 30;
pub const key_s: u32 = 31;
pub const key_l: u32 = 38;
pub const key_leftshift: u32 = 42;
pub const key_rightshift: u32 = 54;
pub const key_leftalt: u32 = 56;
pub const key_scrolllock: u32 = 70;
pub const key_rightctrl: u32 = 97;
pub const key_rightalt: u32 = 100;
pub const key_pause: u32 = 119;
pub const key_leftmeta: u32 = 125;
pub const key_rightmeta: u32 = 126;

/// KEY_F1 .. KEY_F12, in order (F11 and F12 are not next to F10).
pub const function_keys = [12]u32{ 59, 60, 61, 62, 63, 64, 65, 66, 67, 68, 87, 88 };

pub const btn_left: u32 = 0x110;
pub const btn_right: u32 = 0x111;
pub const btn_middle: u32 = 0x112;
