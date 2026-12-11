# AiO 媒体库标准制式规范（全开放行业标准）

AiO 坚持 **本地优先、无格式绑定（Zero Lock-in）、开放行业标准** 原则。所有推荐制式均可被业界主流第三方软件直接打开。

---

## 1. 小说与电子书（`Novels/`）

- **首选归档制式**：**标准 EPUB 3（`.epub`）**
  - 结构要求：
    - ZIP 第一个条目必须为无压缩（`STORED`）的 `mimetype`（内容 `application/epub+zip`）；
    - `META-INF/container.xml` 指向 `OEBPS/content.opf`；
    - OPF 元数据完整包含 `<dc:title>`、`<dc:creator>`、`<dc:language>`、`<dc:description>`（简介）、`<dc:subject>`（标签，可多个）与封面声明（同时提供 EPUB 3 `properties="cover-image"` 与 EPUB 2 `<meta name="cover"/>`）；
    - 同时提供 EPUB 3 `OEBPS/nav.xhtml` 与 EPUB 2 `OEBPS/toc.ncx` 双目录；
    - 封面与插图均以二进制图片文件打包在 `OEBPS/images/` 下（无压缩 `STORED`），正文通过相对路径 `<img src="../images/..."/>` 引用；
    - 正文按章拆分为独立 `OEBPS/text/chXXXX.xhtml`，便于按章秒开与滑动窗口按需加载。
- **直接兼容格式**：
  - **`.txt`**（自动编码识别 UTF-8 / UTF-16 / GB18030，智能分章）
  - **`.pdf`**（调用系统原生引擎零膨胀高清直读：Android `PdfRenderer` / Windows WinRT `Windows.Data.Pdf`，自动提取首页封面，支持连续滚读 / 单页 / 平板双页 / 缩放 / 夜间反色护眼）

---

## 2. 漫画（`Comics/`）

- **首选归档制式**：**作品目录 + 分话无损 `.cbz` + `ComicInfo.xml`**
  - 推荐目录结构：
    ```text
    Comics/
      作品名/
        ComicInfo.xml            # 可选：作品级元数据（作者/简介/标签/阅读方向）
        cover.jpg                # 可选：作品封面
        001 - 第1话.cbz          # 每话 1 个无损（STORE）ZIP 归档，内含排序图片 + 可选单话 ComicInfo.xml
        002 - 第2话.cbz
    ```
  - 优势：`.webp` / `.jpg` / `.png` 用无压缩 STORE 打进 `.cbz` 零画质损失、体积不变，既大幅提升 P2P 同步速度，又支持按话增量更新和单话删除替换。
- **直接兼容格式**：
  - 原始零散图片章节文件夹（含 `.webp` / `.jpg` / `.jpeg` / `.png` / `.avif`）
  - `.zip` 漫画压缩包

---

## 3. 音乐（`Music/`）

- **首选归档制式**：**`.flac`**（内嵌标签、高清专辑封面与歌词，或同名 `.lrc` 伴随文件）
- **直接兼容格式**：`.flac` / `.mp3` / `.m4a` / `.ogg` / `.opus` / `.wav` / `.aac` / `.ape` / `.wv` + 同名或内嵌双语 `.lrc`
