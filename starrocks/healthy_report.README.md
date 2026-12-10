# healthy_report.py：表与 Tablet 大小统计

通过 FE MySQL 协议读取表元数据，每张表输出一行、固定七列。只执行 SHOW 查询，不修改数据。默认输出 CSV，不生成额外模块报告或摘要 JSON。

## 安装与使用

需要 Python 3.6 或更高版本，依赖版本需与 Python 匹配。

```bash
python3 -m pip install pymysql
python3 starrocks/healthy_report.py \
  --host 192.0.2.10 --port 9030 \
  --user root --password 'your_password' \
  --databases db1,db2 \
  --format csv --output-dir ./reports
```

无密码时传 `--password ''`。默认 CSV 仅依赖 PyMySQL 和 Python 标准库；table 格式另需 `prettytable`，yaml 格式另需 `pyyaml`。本目录历史 `requirements.txt` 并非该精简脚本的最小依赖列表。

## 输出字段与口径

| 字段 | 含义 / 数据来源 |
| --- | --- |
| `db_name` | 数据库名 |
| `tb_name` | 表名 |
| `data_size` | `SHOW DATA FROM db.table` 的表总 Size，换算为 MB |
| `avg_tablet_size` | 上述表总字节数 ÷ ReplicaCount，再换算为 MB，即平均每个分桶副本的大小 |
| `partition_count` | `SHOW PARTITIONS FROM db.table` 返回的分区记录数 |
| `replica_counts` | `SHOW DATA FROM db.table` 的表总 ReplicaCount |
| `sqrt` | `SHOW TABLET FROM db.table` 中正大小 DataSize 的样本标准差，MB，使用 ddof=1 |

所有 MB 均按 1024² 字节换算，大小及标准差保留两位小数。平均值使用未舍入字节数计算。

根据 [StarRocks SHOW DATA 官方说明](https://docs.starrocks.io/docs/sql-reference/sql-statements/Database/SHOW_DATA/)，Size 包含全部副本的数据量，以及表下索引/同步物化视图对应的数据。脚本优先读取 IndexName 为 Total 的汇总行；无 Total 时累加各索引明细，避免将明细和汇总重复计算。ReplicaCount 采用同一组行，以保持平均值分子分母的口径一致。

因此，多副本表不将总大小直接除以逻辑桶数；否则平均大小会包含副本倍数。`replica_counts` 也不再使用旧版的“各分区 Buckets × ReplicationNum”推算，有 rollup 时两者可能不同。它不是每个 Tablet 的副本配置数（例如 3），也不是副本健康检查结果。

标准差沿用旧版正大小样本口径：排除零大小 Tablet，只有一个或全部样本为 0 时为 0。SHOW TABLET 返回空结果时，只有 SHOW DATA 明确表大小为 0，标准差才记为 0，否则记为未知并报错。SHOW DATA 和 SHOW TABLET 的索引/副本统计范围受目标版本影响，avg_tablet_size 和 sqrt 不保证是同一组样本的统计量。

示例（模拟数据）：

```csv
db_name,tb_name,data_size,avg_tablet_size,partition_count,replica_counts,sqrt
test_db,orders,3072.0,128.0,2,24,16.5
test_db,events,1024.0,85.33,1,12,8.2
```

文件名示例：

```text
reports/health_report_tablets_20261207_160000_123456.csv
```

CSV 使用 UTF-8 BOM 编码，便于 Excel 识别中文。库表名中的逗号、引号和换行按标准 CSV 转义。空结果仍输出表头。其他格式也仅包含上述七个字段。

## 参数

| 参数 | 默认值 | 作用 |
| --- | --- | --- |
| `--host` | 必填 | FE 地址 |
| `--port` | 必填 | FE 查询端口，通常为 9030 |
| `--user` | 必填 | 登录账号 |
| `--password` | 必填 | 密码，允许空字符串 |
| `--databases` | 全部可见用户库 | 逗号分隔，去除空格并去重；两种部署模式均适用 |
| `--format` | `csv` | `csv`、`table`、`json`、`yaml` |
| `--output-dir` | `./reports` | 报告目录，自动创建 |
| `--connect-timeout` | `10` | 连接超时，秒 |
| `--read-timeout` | `60` | 读取超时，秒 |
| `--write-timeout` | `60` | 写入超时，秒 |
| `--debug` | 关闭 | 将表级采集 SQL 打印到标准错误 |
| `-h` / `--help` | — | 显示帮助 |

精简版移除 `--module`、`--mode`、`--replica`、`--bucket`、`--partition_size`。旧命令请删去这些参数，无需再选择 tablets 模块。保留 table/JSON/YAML/CSV 四种格式。

## 查询与错误处理

通过 SHOW PROC 枚举数据库和表，仅处理 OLAP、CLOUD_NATIVE 类型，跳过 `information_schema`、`_statistics_`、`starrocks_monitor`。账号需要查看目标库表及执行各 SHOW 命令的权限。

每张表执行 SHOW DATA、SHOW PARTITIONS、SHOW TABLET，不再查询 SHOW CREATE TABLE。串行复用连接；连接丢失（错误码 0、2006、2013）时仅重连重试当前查询一次，权限等错误不重试。超时是单次网络操作超时，不是巡检总时限。

单张表的某项查询失败时，保留该表以及其他已知指标，继续采集其他指标和表。失败项在 CSV 留空、JSON/YAML 为 null、table 为 N/A；错误原因打印到标准错误，不占用报告字段。大小解析失败不会被当作 0。

| 退出码 | 含义 |
| --- | --- |
| `0` | 采集与文件保存成功 |
| `1` | 数据库发现、报告格式化或文件保存等运行失败 |
| `2` | 报告已输出但部分查询失败；也用于命令行参数错误（此时不采集） |

没有分区的表分区数为 0；ReplicaCount 为 0 时平均值为空，不做除零。输出只有一个报告文件，不额外写摘要。检查自动任务时请同时检查退出码和标准错误。

脚本依赖目标版本 SHOW 返回字段，未连接真实集群验证所有版本；扫描不是一致性快照，采集期间的数据变化可能导致各指标不完全一致。

## 离线回归验证

在仓库根目录执行，无需连接集群：

```bash
python3 -B -m unittest discover -s starrocks/tests -v
```
