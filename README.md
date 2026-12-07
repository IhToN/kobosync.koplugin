# Kobo sync for KOReader

A KOReader plugin for Kobo e-readers. Books you read in KOReader count in
Kobo's own library and statistics: progress, finished status, reading time,
sessions and page turns.

Each time a book is closed in KOReader, the plugin writes that book's progress
and the new reading to Kobo's database. Kobo shows it after its next restart.

## Requirements

- A Kobo e-reader with KOReader, and KOReader's "Reading statistics" plugin enabled.
- The book must be in Kobo's library (Kobo must have seen the file).
- Tested on a Kobo Libra, firmware 4.38, KOReader v2026.07.1. Nothing else has been tried.

## Installation

- Download `kobosync.koplugin.zip` from the [latest release](https://github.com/IhToN/kobosync.koplugin/releases/latest) and unzip it.
- Copy the `kobosync.koplugin` folder to `.adds/koreader/plugins/` on the device.
- Restart KOReader. The menu is in Tools → More tools → Kobo sync.

Back up `.kobo/KoboReader.sqlite` first. This plugin writes to it.

## How it works

- KOReader stops Kobo's interface (Nickel) while it runs, so the database is free.
  The plugin refuses to write if Nickel is running.
- Progress goes to the book's row of the `content` table. Kobo is never moved backwards.
- Statistics go to two records per book in the `Event` table (types 3 and 46),
  in Kobo's own serialized format, with a valid checksum.
- Only the reading recorded since the last push is added, so reading done in
  Kobo's own reader is kept and nothing is counted twice.
- Each book is one transaction. On any error nothing is written.

## Limits

- Only the book being closed is synced. For the reading you did before
  installing the plugin, see `tools/import.py`, which runs on a computer
  against a copy of the database.
- The position is pushed at chapter level.
- One direction only: KOReader to Kobo.
- The statistics format is reverse-engineered and may change with a firmware
  update. Records the plugin cannot parse are left alone.

## Development

- `kobodb.lua` and `qvariant.lua` have no KOReader dependencies.
- `test/` runs them with LuaJIT against copies of your own databases. It needs
  the [lua-ljsqlite3](https://github.com/stepelu/lua-ljsqlite3) binding in
  `test/lua-ljsqlite3/init.lua`.

## Acknowledgment

The checksum of Kobo's `Event` records was worked out by koboj on
[MobileRead](https://www.mobileread.com/forums/showthread.php?p=4593835).
