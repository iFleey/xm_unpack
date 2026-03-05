# xm_unpack

[中文文档](README.md)

`xm_unpack` is a Zig CLI tool for decoding Ximalaya `.xm` audio files into playable output files.

## Quick Start

```bash
zig build -Doptimize=ReleaseFast
./zig-out/bin/xm_unpack --help
```

## Build

Build release for current host:

```bash
zig build -Doptimize=ReleaseFast
```

Cross-compile Windows release artifact:

```bash
zig build -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseFast
```

Build output is written to `zig-out/bin/`.

## Notes

This project is for research and lawful personal data processing. Ensure your usage complies with local law and platform terms.

## Acknowledgements

- [Aynakeya - 喜马拉雅 XM 文件逆向分析（上）](https://www.aynakeya.com/articles/ctf/xi-ma-la-ya-xm-wen-jian-jie-mi-ni-xiang-fen-xi/)
- [Aynakeya - 喜马拉雅 XM 文件逆向分析（下）](https://www.aynakeya.com/articles/ctf/xi-ma-la-ya-xm-wen-jian-jie-mi-ni-xiang-fen-xi-xia/)