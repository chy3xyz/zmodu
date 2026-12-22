# modulith-domains

Declaration example for `Module.domains`. The `shop` module splits `catalog` and `trade.order`. `trade.order` may import catalog only through catalog's public files.

```bash
cd examples/modulith-domains
zig build
# from the repository root, after `zig build zmodu`:
../../zig-out/bin/zmodu doctor .
```

See [Modulith](../../docs/guide/MODULITH.md) §2.4.
