# Codecs for standard external formats

ugreen-link has no libc and no external libraries, so it carries its own small readers and
writers for the standard formats it meets. This file explains how each one is built and why.
The wire facts behind them are in [facts/wire.md](facts/wire.md).

## Local time from TZif (`localtime`)

Paste folder names (`files paste`, `AutoPasteDir`) use the user's local time as `YYYYmmdd-HHMMSS`
(repository exception E1; log timestamps stay UTC). The hardware re-test asked for local time.

**Where the zone comes from.** `utcOffset` takes the value of `$TZ` (read once into `env.Env.tz`):

- an `Area/City` name, optionally with a leading `:` (`tz_name_prefix`), is looked up in the
  zoneinfo folders `zone_dirs` in order: `/etc/zoneinfo` (NixOS keeps them there),
  `/usr/share/zoneinfo`, `/usr/lib/zoneinfo`;
- only plain zone names are looked up: no absolute path, no `..` (`parent_dir`), at most
  `max_zone_name_len` bytes. A TZ value is not trusted with paths;
- otherwise, or when the lookup fails, `/etc/localtime` is read (`ZoneSource`).

Anything unreadable gives UTC (offset 0). `test_source` pins the zone in tests, so the paste
folder's local time is checked end to end with a fixture zone (gate 7 finding G7-M1 L-utc).

**The TZif file (RFC 8536 section 3).** `tzif` names the layout: a header (magic, the version byte,
then six 4-byte counts at `counts_at`: isutcnt, isstdcnt, leapcnt, timecnt, typecnt, charcnt), the
data block, and for version 2 and later (`version_2`) a second header, a 64-bit data block and the
footer. The data block holds the transition times (4 bytes in v1, 8 in v2+), one type index per
transition, the ttinfo records (a 4-byte UTC offset, isdst, the abbreviation index: 6 bytes), the
abbreviations, the leap second records (a time and a 4-byte correction), and one std/wall and one
UT/local indicator byte per type. `blockEnd` adds these up; the whole block must be present, or
the file counts as broken. `max_count` (2^20) bounds each count: a sanity bound, not from the RFC.

`offsetAt` reads the v2+ 64-bit block when there is one (skipping the v1 block), else v1. The
offset at `t` is that of the type of the last transition at or before `t`; before the first
transition, the first type.

**The footer.** After the last transition, or with no transitions, the POSIX TZ string of a v2+
footer (between two `\n`, right after the v2 data block, `footer`) decides when it parses. That
matters because slim zone files end their table at the last rule change, and every file ends it
by 2037 (RFC 8536 3.3). When the footer does not parse, the last transition's type stays.

**POSIX TZ strings (RFC 8536 3.3 and 3.3.1).** `Posix` and `posix_tz` take
`std offset [dst [offset] ,start[/time],end[/time]]`:

- names have 3 or more letters, or are quoted in `<...>` (letters, digits, `+`, `-`);
- offsets are `[+-]hh[:mm[:ss]]`, positive west of Greenwich (stored east-positive), hours up to
  24; the DST offset defaults to one hour ahead of standard time;
- rule times default to 02:00 and are signed with hours up to 167 (3.3.1);
- rules are `Mm.w.d` (month 1..12, week 1..5 where week 5 is the last such weekday, weekday
  Sunday = 0 .. Saturday = 6), `Jn` (1..365, February 29 never counted, so from `J60` (March 1)
  on a leap year's days are one later) or `n` (0..365);
- a DST name without rules is not guessed (POSIX leaves it to the implementation): no offset.

`Posix.offsetAt` works in the year of local standard time, with the start transition in standard
time and the end in DST. When the start falls after the end in the year (the southern
hemisphere), DST spans the new year. Times farther out than `max_abs_time` (2^40 s, about 34 800
years) are not computed.

**The calendar.** `civil` counts the proleptic Gregorian calendar with H. Hinnant's civil-date
algorithms (`days_from_civil`, `civil_from_days`): years start on March 1 (month index 0) and end
with February (11), so January and February belong to the next year (`mp_january`); an era is
400 years; `epoch_shift_days` is the day count from 0000-03-01 to 1970-01-01; the day of the year
of month index `mp` is (153 * mp + 2) / 5, and back (5 * doy + 2) / 153. 1970-01-01 was a
Thursday (`epoch_wday`, Sunday = 0).
