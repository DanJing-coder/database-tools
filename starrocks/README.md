# StarRocks 表与 Tablet 大小统计

`healthy_report.py` 每张表仅输出：库名、表名、SHOW DATA 表大小、平均分桶副本大小、分区数、ReplicaCount、Tablet 大小标准差。默认 CSV，支持 table、JSON、YAML。

```bash
python3 -m pip install pymysql
python3 starrocks/healthy_report.py \
  --host 192.0.2.10 --port 9030 \
  --user root \
  --databases db1,db2 --format csv --output-dir ./reports
```

完整参数、统计口径和错误处理见 [healthy_report.README.md](healthy_report.README.md)。精简版不再需要 `--module`、`--mode` 等旧模块参数。

默认在终端隐藏输入密码；自动化任务支持 `--password-env NAME` 从指定环境变量读取。详见完整 README。
