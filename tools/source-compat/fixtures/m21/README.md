# M21 离线 Fixture 样本库

该目录只保存人工构造、结构等价的解析样本，不包含真实站点私有内容、账号、
Cookie、Token 或访问参数。本地 Mock 响应用于验证请求协议，不代表真实网站验证。

## 目录

| 路径 | 数量 | 内容 |
| --- | ---: | --- |
| `html/` | 13 | 搜索列表、嵌套列表、详情、目录、正文、正文分页、懒加载图片、特殊字符、空列表、异常 HTML、内嵌 JSON、低置信度标记 |
| `json/` | 9 | 顶层数组/对象、嵌套对象/数组、空数组、null 与混合类型、JSONPath 过滤、目录多结构与嵌套正文 |
| `requests/` | 8 | GET、表单 POST、JSON POST、Header、Cookie、GBK、分页、对象型请求 |
| `webcontext/` | 6 | 静态页、动态渲染、Cookie 依赖、页面目录、页面分页、超时失败 |
| `e2e/` | 3 | HTML 小说、JSON 小说、漫画书源 |
| `regression/` | 4 | XPath 合并、实体解码、相对 URL、目录分页合并 |
| `xml/` | 1 | XML 根节点与层级结构 |
| `encoding/` | 1 | 无声明 GBK / GB18030 字节样本 |
| `inference/` | 1 | M22 规则优先级与声明修订样本源 |
| `execution/` | 1 | M23 动态 Header、隔离、取消超时与 POST 分页脚本 |

`cases/` 保存 65 个结构化用例及对应 Expected。每个用例声明来源类别、业务阶段、
解析技术、覆盖能力、隐私说明、输入文件和预期结果。`manifest.json` 声明用例目录
与总数；执行器会拒绝缺少元数据、重复 ID 或总数不一致的清单。

## Expected 覆盖

- HTML / CSS / XPath：字段文本、属性、顺序、相对地址、段落、图片顺序、空结果与异常恢复。
- JSONPath：引用、过滤、结构遍历、结果顺序与原始类型。
- Request Spec / Transport：方法、URL、查询参数、Header、请求体和字节编码解码。
- WebContext：生产页面垫片、结果信封、Cookie 状态、同步请求回放、超时与轮数上限。
- End-to-End：书源导入预览、规则配置解析、搜索、目录、正文和漫画图片提取。
- Runtime Inference：响应结构、MIME 冲突、编码置信度、分页与页面上下文、规则优先级、失效与并发隔离。
- Request Execution：动态 Header 上下文、声明修订失效、跨书源 Cookie/Header 隔离、
  请求超时与取消、远程 jsLib 隔离、POST 目录/小说/漫画分页身份与去重。

## 执行

```bash
bash tools/source-compat/fixtures-test.sh
```

入口会编译项目中的真实生产源码，启动仅监听本机的 Mock HTTP 服务，并输出断言数、
样本数、八个测试分组以及逐条失败差异。测试不访问互联网，不修改书源原始 JSON。

新增样本时必须同时提交输入、Expected、元数据，并更新 `manifest.json` 的总数。
