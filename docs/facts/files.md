# Facts: file transfer

Reverse-engineering facts behind the file transfer code (`files.zig`, `file_reader.zig`,
`file_writer.zig`); see the [documentation index](../README.md) and [files.md](../files.md).
Addresses are in the macOS framework unless noted ([reverse-engineering.md](../reverse-engineering.md)).

| ID | Fact | Source | Consequence in the code |
|---|---|---|---|
| FF-001 | The app's receiver pauses the sender (type 5, later 0x85 code 0) when its writer ring has no free chunk, and resumes once it has drained. | `GlReceiveAndWriteFile` @0x53e8, @0x543e..0x5473 | `FileWriter.backlogFull`, `FileWriter.backlogDraining`, `session.JobSink.backlog` |
| FF-002 | When `fread` returns fewer bytes than planned (the file shrank after its length was announced), the sender ends the job with 0x07 status 2. | `SendfilesProcess` @0x15ee4 | `file_reader.Kind.short`, `files.Sender.step`, `files.Sender.giveUp` |
