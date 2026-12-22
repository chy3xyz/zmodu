# modulith-domains

Declaration example for `Module.domains`. The `shop` module splits `catalog` and `trade.order`. `trade.order` may import catalog only through catalog's public files. `trade/service.zig` is an aggregate file: it may compose those public files, and a subdomain must not import it.

```bash
cd examples/modulith-domains
zig build
# from the repository root, after `zig build zmodu`:
../../zig-out/bin/zmodu doctor .
```

See [Modulith](../../docs/guide/MODULITH.md) §2.4.
