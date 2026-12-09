# Kept tests

Tests are governed: a test file stays only with evidence. (a) a real product bug it guarded (fixing commit), (b) it pins a security guard or destructive-operation block, (c) it pins an external contract other software depends on. One-time tests are discarded after use. Add a file here with its evidence or do not commit it.

| File | Class | Evidence |
| --- | --- | --- |
| Tests/VoiceInkTests/NotificationManagerTests.swift | a | Regression for NSViewUpdateConstraints crash when toast shown from a MenuBarExtra action; covers pill layout and deferred present |
