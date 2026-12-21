# AURUM IV Studio · 双语纪念册

在 Mac 上制作四页中英双语 PDF。工具独立运行，不需要 AURUM 账号，也不会读取应用里的信件。请仅使用获准处理的照片与文字。输出为未加密的普通 PDF，交付前请检查收件人及分享权限。

1. 安装 Python 3.10 或以上版本，保留 macOS 的宋体和 Georgia 字体。将 Studio 放在可写文件夹中。双击 Create.command，首次需要联网安装依赖，之后可离线使用。若文件没有执行权限，可在 Studio 目录用终端运行 `bash Create.command`。
2. 打开生成的虚构样册。用纯文本编辑器修改同目录下的 story.json，保留双引号和逗号。names、place、subtitle、from 和 closing_en 用英文，title 和 closing 用中文。letters 保留两段，每段填写署名、中文 zh 与英文 en。
3. 把照片放在 story.json 同一目录。比如将 photos 的值改成 `["cover.jpg", "boat.png"]`。按封面一张、内页各两张、封底一张的顺序，最多六张 JPEG 或 PNG，每张不超过 3600 万像素。照片会居中裁切，缺图位置保留插画。
4. 再次运行 Create.command，打开新的 Keepsake-日期-时间.pdf，核对裁切、姓名、日期和换行。遇到超长内容提示请缩短相应字段。保留原图，交付时只发送核对后的 PDF。

每位客户可独立建文件夹，放入 story.json 和图片，再运行 `bash Create.command "/path/to/story.json"`。不要把私人文件提交到仓库。使用已安装 requirements.txt 的 Python 环境可在此目录运行 `python -m unittest -q test_album`。
