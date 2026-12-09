# Z80 conformance fixtures

`zexdoc.com` and `zexall.com` are Frank Cringle's Z80 instruction exercisers
(CP/M `.com` binaries), obtained from the `testfiles/` directory of
<https://github.com/anotherlin/z80emu>. They run all documented
(`zexdoc`) or documented and undocumented (`zexall`) flag behaviour against
CRC values computed from a real Z80.

Run them with `XCM02_FULL=1 swift test -c release --filter ZEXTests`.
