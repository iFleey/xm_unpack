# xm_unpack

[English](README_en.md)

`xm_unpack` 是一个 Zig 命令行工具，用于将喜马拉雅 `.xm` 音频文件解码为可播放的输出文件。

## 快速开始

```bash
zig build -Doptimize=ReleaseFast
./zig-out/bin/xm_unpack --help
```

## 构建

构建当前平台 Release：

```bash
zig build -Doptimize=ReleaseFast
```

交叉构建 Windows Release：

```bash
zig build -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseFast
```

构建产物输出到 `zig-out/bin/`。

## 说明

本项目用于研究与合法的个人数据处理场景。请确保使用行为符合所在地法律法规及平台条款。

## 致谢

- [Aynakeya - 喜马拉雅 XM 文件逆向分析（上）](https://www.aynakeya.com/articles/ctf/xi-ma-la-ya-xm-wen-jian-jie-mi-ni-xiang-fen-xi/)
- [Aynakeya - 喜马拉雅 XM 文件逆向分析（下）](https://www.aynakeya.com/articles/ctf/xi-ma-la-ya-xm-wen-jian-jie-mi-ni-xiang-fen-xi-xia/)