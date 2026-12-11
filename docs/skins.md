# LidPop 弹窗皮肤规范

LidPop 将**动效引擎**与**视觉皮肤**解耦：核心保留完全开源合规的纯代码矢量造型作为兜底，同时默认启用内置无商标 3D 渲染皮肤目录，并开放本地皮肤目录给用户自行定制耳机外观。

## 1. 皮肤目录与回退链

- **内置默认皮肤**（随应用打包）：`LidPop.app/Contents/Resources/Skins/default/`（源码位于 `platforms/macos/Resources/Skins/default/`）
- **用户本地皮肤根目录**：`~/Library/Application Support/LidPop/Skins/`

可在「设置与校准 → 设备管理 → 弹窗皮肤」中切换皮肤、打开本地皮肤目录或点击刷新按钮热重载。

当某款机型在当前皮肤里缺少贴图时，按以下顺序优雅回退，不会出现空白或报错：
1. 当前选中的本地皮肤包（`local:<目录名>`）
2. 内置默认无商标 3D 渲染皮肤（`default`）
3. 内置纯代码矢量造型（`vector`）

## 2. 零配置命名规范

在 `~/Library/Application Support/LidPop/Skins/` 下新建一个子文件夹（例如 `MyStudio/`）即可成为独立皮肤包。支持 `png`、`webp`、`heic` 格式（带透明通道 RGBA），可直接放在皮肤包根目录或其 `png/`、`assets/` 子目录下：

| 造型 ID | 对应默认设备 |
| --- | --- |
| `airpods_pro` | AirPods Pro / Pro 2 |
| `xiaomi_white` | Redmi Buds 5 Pro（陶瓷白） |
| `xiaomi_black` | 小米曜石黑入耳式 |
| `beats_black` | Beats Studio Pro（曜石黑） |
| `beats_sandstone` | Beats Studio Pro（砂岩米） |
| `airpods_max_silver` | AirPods Max（银色） |
| `airpods_max_midnight` | AirPods Max（午夜色） |

贴图按文件名后缀识别形态：
- `<id>.<ext>`：整机开盖态单图（如 `beats_black.png`）
- `<id>_front.<ext>` + `<id>_upper.<ext>`：双层开盖模式（前壳稳住作遮罩，上盖与耳机从后方滑升；两者成对生效）
- `<id>_closed.<ext>`：可选的合盖状态贴图；未提供时，合盖态会自动保持完整机身微缩轻沉，避免半截切平

## 3. 可选 `skin.json` 清单

可在皮肤包根目录放置 `skin.json` 自定义名称、描述或显式覆盖图片路径与微调参数（所有字段均可选；路径仅允许当前皮肤目录内的相对路径）：

```json
{
  "name": "我的 3D 渲染皮肤",
  "author": "YourName",
  "description": "无商标影棚渲染版",
  "models": {
    "airpods_pro": {
      "front": "png/airpods_pro_front.png",
      "upper": "png/airpods_pro_upper.png",
      "closed": "png/airpods_pro_closed.png",
      "scale": 1.0,
      "offsetY": 0
    },
    "beats_sandstone": {
      "full": "png/beats_sandstone.png",
      "scale": 0.96,
      "offsetY": -2
    }
  }
}
```
