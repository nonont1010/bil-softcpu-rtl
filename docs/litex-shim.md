# litex_server shim (QEMU ↔ real board path)

**Status:** sim-proven against LiteX's own Etherbone client/server code. **No board has been used;
no on-silicon claim.**

`tools/litex_mmio_shim.py` serves the 8-byte QEMU bridge protocol (same as `tb/mmio_server_main.cpp`,
client: bilkrnl `softcpu/qemu/bil_mmio_link.c`) and forwards each word access to a device behind a
running `litex_server`, via LiteX's `RemoteClient`. So QEMU's `-device bil-softcpu,backend=HOST:PORT`
works unchanged against the Verilator sim *or* a board.

```
QEMU bil-softcpu ──8-byte link──▶ litex_mmio_shim.py ──Etherbone/TCP──▶ litex_server ──UART/UDP/PCIe──▶ board
                                  (RemoteClient)                         (real board)
                                                                    or  litex_server_sim.py ─▶ Verilator
```

## Use on a board

```sh
litex_server --uart --uart-port /dev/ttyUSB0 &                 # or --udp / --pcie
python3 tools/litex_mmio_shim.py --litex localhost:1234 --base 0x80000000   # prints PORT n
qemu-system-aarch64 ... -device bil-softcpu,backend=127.0.0.1:<n>
```

`--base` is the SoC bus address where the SoftISA window (64 KiB, MAGIC `BIL1` at +0) is mapped
(`soc/bil_litex.py`; the sim SoC uses `0x80000000`). The shim refuses to start unless MAGIC reads back.

## Semantics that differ from the Verilator server

| Topic | Behaviour |
|-------|-----------|
| RESET / new connection | A board cannot be power-cycled over the bus. The shim writes `CMD=RESET_ZEROIZE` (device ends in `DISPOSED` or stays `IDLE`, not guaranteed `IDLE`). `--soc-reset ADDR[:VAL]` writes a SoC-reset register first and re-probes MAGIC. |
| Errors | Etherbone has no error channel, so a faulting bus access cannot return `BUS_ERR`. `RemoteClient.read` returns `0` on timeout; the shim uses a strict read that raises instead. Timeout/EOF ⇒ `BUS_ERR` and the connection is dropped. |
| Timeout | `--timeout` (default 120 s) per access; a `RUN` blocks the bus for the whole program. |
| `idle` | Refreshed from `STATUS` after each `CMD` write (`STATUS != RUNNING`). |
| Auth | None; loopback only, like the Verilator server. |
| Speed | One Etherbone round trip per word; a UART link is far slower than the sim. |

## Proof (sim)

`make -C sim litex-shim` (needs `.venv-litex`, i.e. `pip install litex`): the Verilator MMIO server sits
behind LiteX's real `RemoteServer` (`tools/litex_server_sim.py`), the shim on LiteX's real
`RemoteClient`; `tools/test_litex_shim.py` checks protocol replies and failure modes (hung board ⇒
`BUS_ERR`, wrong base, no server). The bilkrnl side drives all 14 PARITY vectors (RUN + STEP) and the
QEMU C-model-vs-RTL differential through this chain: `scripts/bilisa-board-bridge.sh`.
