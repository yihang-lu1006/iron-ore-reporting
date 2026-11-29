-- ============================================================================
-- build_mart.sql  —— 从零重建 IRON_ORE 数据库的全部对象
-- ============================================================================
-- 陆怿行 (Eric Lu) · 模块 3 产出物
-- 数据：data/ 下 6 个合成 CSV（铁矿石销售模拟数据，非真实业务数据）
-- 架构：RAW（原样）→ STAGING（清洗）→ MART（星型模型，供 Power BI）
--
-- 用法：Snowsight worksheet 里从上往下跑，或 snowsql -f sql/build_mart.sql
--      本脚本**可重复运行**（幂等）：容器用 IF NOT EXISTS，表用 OR REPLACE
--
-- 环境（2026-11-27 建）：
--   Account   WRDECWN-ZG12486   Enterprise / Azure / Australia East
--   Warehouse COMPUTE_WH        X-Small, AUTO_SUSPEND = 60
--   试用到期  2026-12-27
--
-- ----------------------------------------------------------------------------
-- 目录（Ctrl+F 搜方括号里的编号可跳转）
-- ----------------------------------------------------------------------------
--   [0]    容器
--     [0.1]  database + 三个 schema
--     [0.2]  内部 Stage（CSV 暂存区）
--   [1]    RAW —— 原样落地，全部 VARCHAR
--     [1.0]  ⭐ 设计决定：为什么 RAW 层不声明类型
--     [1.1]  FACT_SALES              成交明细          1,843 行
--     [1.2]  DIM_CUSTOMER            客户维度             13 行
--     [1.3]  DIM_PORT                港口维度              8 行
--     [1.4]  DIM_PRODUCT             矿种维度              7 行
--     [1.5]  FACT_INDEX_PRICE        指数价格（日）      434 行
--     [1.6]  FACT_PORT_INVENTORY     港口库存（周快照）  4,872 行
--     [1.9]  RAW 层验收（行数对账）
--   [2]    STAGING —— 清洗、转类型
--     [2.0]  ⭐ 设计决定：为什么不加 NOT NULL / 主键约束，走"质检捞"
--     [2.1]  ⭐ 数据字典 —— 同名 / 同义列必须同类型
--     [2.2]  STG_FACT_SALES          成交明细          1,843 行
--     [2.3]  STG_DIM_CUSTOMER        客户维度             13 行
--     [2.4]  STG_DIM_PORT            港口维度              8 行
--     [2.5]  STG_DIM_PRODUCT         矿种维度              7 行
--     [2.6]  STG_FACT_INDEX_PRICE    指数价格（日）      434 行
--     [2.7]  STG_FACT_PORT_INVENTORY 港口库存（周快照）  4,872 行
--     [2.8]  拒绝表（预留）
--     [2.9]  STAGING 层验收（三层，一个 UNION ALL）
--   [3]    MART —— 星型模型（待写）
-- ============================================================================



-- ############################################################################
-- [0] 容器
-- ############################################################################

-- [0.1] database + 三个 schema
--   用 IF NOT EXISTS 而不是 OR REPLACE：容器不该被反复推倒——OR REPLACE 会连同
--   里面的全部对象和授权一起删掉。只有"能从源头重算出来"的表才适合 OR REPLACE。
CREATE DATABASE IF NOT EXISTS IRON_ORE;

CREATE SCHEMA IF NOT EXISTS IRON_ORE.RAW;        -- 原样落地，不做任何解释
CREATE SCHEMA IF NOT EXISTS IRON_ORE.STAGING;    -- 清洗、转类型、去重
CREATE SCHEMA IF NOT EXISTS IRON_ORE.MART;       -- 星型模型，面向消费


-- [0.2] 内部 Stage —— 本地 CSV 的暂存区
--   FILE_FORMAT 挂在 Stage 上 → 后面每个 COPY INTO 不用重复声明。
--   SKIP_HEADER = 1                     跳过列名行。不写的话表头会被当成一条数据
--                                       （Power Query 里 2026-10-13 踩过同一个坑）
--   FIELD_OPTIONALLY_ENCLOSED_BY = '"'  字段可能被双引号包着（值里含逗号时）。
--                                       不写的话 "华东,特钢" 会被拆成两列
CREATE STAGE IF NOT EXISTS IRON_ORE.RAW.CSV_STAGE
  FILE_FORMAT = ( TYPE = CSV SKIP_HEADER = 1 FIELD_OPTIONALLY_ENCLOSED_BY = '"' );

--   文件上传不在本脚本内（worksheet 看不到本地磁盘）。两条路：
--     a) Snowsight → Catalog → IRON_ORE → RAW → Stages → CSV_STAGE → + Files
--     b) SnowSQL:  PUT file://<repo>/data/*.csv @IRON_ORE.RAW.CSV_STAGE AUTO_COMPRESS=TRUE;
--   差别：PUT 默认自动 gzip 且支持通配符/并行，界面上传不压缩、只能一个个点。
--   生产上两者都不用——数据已在 Azure Blob / S3 上，改用 External Stage，
--   COPY INTO 的写法完全一样，只是 Stage 指向别人的存储桶。
LIST @IRON_ORE.RAW.CSV_STAGE;   -- 验收：应为 6 个文件



-- ############################################################################
-- [1] RAW —— 原样落地
-- ############################################################################

-- [1.0] ⭐ 设计决定：为什么 RAW 层所有列都是 VARCHAR
--   RAW 的职责是"一个字节都不改"。在这里声明类型只有两种结果——遇到脏值时整批
--   装载失败，或者悄悄转错（Power Query 自动"更改的类型"把 "9.43%" 变成 0.0943、
--   区域设置把 02-Jan-26 读成 2002 年，都是这个毛病）。
--   存成文本 → 装载永远不失败；类型转换推到 STAGING，在那里可控、可记录失败行。
--
--   三条贯穿本节的注意事项：
--   (a) 列顺序必须和 CSV 一致——COPY INTO 默认按**位置**对应，不认列名。
--       想按列名对应要写 MATCH_BY_COLUMN_NAME = CASE_INSENSITIVE。
--   (b) COPY INTO 有装载历史（默认 64 天），同一文件重复装会被**跳过**并返回
--       0 rows loaded（不报错）。CREATE OR REPLACE TABLE 会重置该表的历史，
--       所以整段重跑没问题；只重跑 COPY INTO 需加 FORCE = TRUE。
--       这个"跳过重复"是特性：生产上定时重跑只装新文件，天然幂等。
--   (c) 列名一律不加引号 → Snowflake 存成大写。加引号才会保留小写，但那是
--       反模式（之后每次引用都得带引号）。大写带来的后果见 [3] 的说明。


-- [1.1] FACT_SALES —— 成交明细，整个模型的事实表核心
CREATE OR REPLACE TABLE IRON_ORE.RAW.FACT_SALES (
  SALE_ID            VARCHAR,
  SALE_DATE          VARCHAR,
  CUSTOMER_ID        VARCHAR,
  PRODUCT_ID         VARCHAR,
  PORT_ID            VARCHAR,
  TONNES_WET         VARCHAR,
  MOISTURE_PCT       VARCHAR,
  PRICE_RMB_PER_WMT  VARCHAR,
  AMOUNT_RMB         VARCHAR,
  INDEX_USD_PER_DMT  VARCHAR,
  USD_CNY_RATE       VARCHAR,
  SALESPERSON        VARCHAR
);

COPY INTO IRON_ORE.RAW.FACT_SALES
FROM @IRON_ORE.RAW.CSV_STAGE/02_fact_sales.csv;
-- ✅ 2026-11-27 验证：1,843 行
--    含 5 条孤儿成交（customer_id = 999/998/997，在 dim_customer 里查不到），
--    金额 51,915,733.61。这 5 条是刻意保留的——删掉总账就对不上。
--    MART 层会把它们归到未知成员 -1。


-- [1.2] DIM_CUSTOMER —— 客户维度（13 个正式客户）
--   未知成员 -1 不在源数据里，在 [3] MART 层才补——RAW 只放源系统给什么。
CREATE OR REPLACE TABLE IRON_ORE.RAW.DIM_CUSTOMER (
  CUSTOMER_ID    VARCHAR,
  CUSTOMER_NAME  VARCHAR,
  CUSTOMER_TYPE  VARCHAR,   -- 钢厂 8 / 贸易商 5
  REGION         VARCHAR,   -- 华东 8 / 华北 4 / 华中 1
  PROVINCE       VARCHAR,
  CREDIT_DAYS    VARCHAR    -- 账期天数，15 / 30 / 45 / 60
);

COPY INTO IRON_ORE.RAW.DIM_CUSTOMER
FROM @IRON_ORE.RAW.CSV_STAGE/02_dim_customer.csv;
-- 预期 13 行


-- [1.3] DIM_PORT —— 港口维度（8 个港口）
--   注意列顺序：province 在 region 之前，和 DIM_CUSTOMER 一致。
CREATE OR REPLACE TABLE IRON_ORE.RAW.DIM_PORT (
  PORT_ID       VARCHAR,
  PORT_NAME     VARCHAR,
  PORT_NAME_EN  VARCHAR,
  PROVINCE      VARCHAR,
  REGION        VARCHAR
);

COPY INTO IRON_ORE.RAW.DIM_PORT
FROM @IRON_ORE.RAW.CSV_STAGE/02_dim_port.csv;
-- 预期 8 行


-- [1.4] DIM_PRODUCT —— 矿种维度（7 个矿种 + 品位化验指标）
--   FE_CONTENT 等是品位，不可加度量（求和无意义），MART 层要设 Summarize by = None。
CREATE OR REPLACE TABLE IRON_ORE.RAW.DIM_PRODUCT (
  PRODUCT_ID       VARCHAR,
  PRODUCT_NAME     VARCHAR,   -- PB粉 / PB块 / 纽曼粉 / 纽曼块 / 金布巴粉 / 麦克粉 / 杨迪粉
  PRODUCT_NAME_EN  VARCHAR,
  PRODUCT_TYPE     VARCHAR,   -- 粉矿 / 块矿
  FE_CONTENT       VARCHAR,   -- 铁品位 %
  SIO2             VARCHAR,
  AL2O3            VARCHAR,
  P_CONTENT        VARCHAR,
  S_CONTENT        VARCHAR
);

COPY INTO IRON_ORE.RAW.DIM_PRODUCT
FROM @IRON_ORE.RAW.CSV_STAGE/02_dim_product.csv;
-- 预期 7 行


-- [1.5] FACT_INDEX_PRICE —— 普氏类指数价格，一行 = 一个工作日
--   不可加度量：指数价求和无意义，只能取期末 / 期间平均。
CREATE OR REPLACE TABLE IRON_ORE.RAW.FACT_INDEX_PRICE (
  PRICE_DATE    VARCHAR,
  INDEX_NAME    VARCHAR,
  USD_PER_DMT   VARCHAR,   -- 美元 / 干吨
  USD_CNY_RATE  VARCHAR
);

COPY INTO IRON_ORE.RAW.FACT_INDEX_PRICE
FROM @IRON_ORE.RAW.CSV_STAGE/03_fact_index_price.csv;
-- 预期 434 行（仅工作日，所以不是 730）


-- [1.6] FACT_PORT_INVENTORY —— 港口库存周快照
--   粒度：87 个周五 × 8 港口 × 7 矿种 = 4,872 行。
--   ⚠️ 半可加：库存是**存量**不是流量，沿时间不能相加——直接 SUM 会把同一批矿
--      数 4–5 次（总计 23.39 亿吨 vs 真实约 2,650 万吨，大 88 倍且不报错）。
--      只能取期末（最后一个有数据的日期）或期间平均。
CREATE OR REPLACE TABLE IRON_ORE.RAW.FACT_PORT_INVENTORY (
  SNAPSHOT_DATE  VARCHAR,
  PORT_ID        VARCHAR,
  PRODUCT_ID     VARCHAR,
  STOCK_TONNES   VARCHAR
);

COPY INTO IRON_ORE.RAW.FACT_PORT_INVENTORY
FROM @IRON_ORE.RAW.CSV_STAGE/03_fact_port_inventory.csv;
-- 预期 4,872 行


-- [1.9] RAW 层验收 —— 行数对账
--   写成一个 UNION ALL 而不是跑 6 次 COUNT(*)：一屏看完、实际与预期并排、
--   而且这段本身可重复运行，每次重建都跑它。
--   （延续 sql/data_quality_checks.sql 的思路：对账要写成能重跑的查询。）
SELECT 'FACT_SALES'          AS TABLE_NAME, COUNT(*) AS ROW_COUNT, 1843 AS EXPECTED FROM IRON_ORE.RAW.FACT_SALES
UNION ALL SELECT 'DIM_CUSTOMER',        COUNT(*),   13 FROM IRON_ORE.RAW.DIM_CUSTOMER
UNION ALL SELECT 'DIM_PORT',            COUNT(*),    8 FROM IRON_ORE.RAW.DIM_PORT
UNION ALL SELECT 'DIM_PRODUCT',         COUNT(*),    7 FROM IRON_ORE.RAW.DIM_PRODUCT
UNION ALL SELECT 'FACT_INDEX_PRICE',    COUNT(*),  434 FROM IRON_ORE.RAW.FACT_INDEX_PRICE
UNION ALL SELECT 'FACT_PORT_INVENTORY', COUNT(*), 4872 FROM IRON_ORE.RAW.FACT_PORT_INVENTORY
ORDER BY 1;



-- ############################################################################
-- [2] STAGING —— 清洗、转类型
-- ############################################################################

-- [2.0] ⭐ 设计决定：为什么这一层不加 NOT NULL / 主键约束
--   Snowflake 只真正执行【数据类型】和【NOT NULL】两种约束。
--   PRIMARY KEY / UNIQUE / FOREIGN KEY 只存元数据、不执行；CHECK 根本不支持。
--   （DESCRIBE TABLE 的 check 列整列 null，是实物证据。）
--
--   既然 CHECK 用不了，选择只剩两个：
--     (a) 给关键列加 NOT NULL —— 引擎强制，脏数据进不来，但管线会直接断
--     (b) 不加约束，靠 [2.9] 的质检查询捞 —— 数据照进，但你知道它在
--
--   本项目选 (b)，和 RAW 层"装载永不失败"是同一条原则（见 [1.0]）。
--   这也是现代 ELT 的主流做法（dbt 就是这个模式：不建约束，把检查写成
--   管线里的一个 test 步骤）。
--
--   ⚠️ 代价：约束是【引擎】强制的，质检是【流程】强制的，而流程会被人跳过。
--      所以 [2.9] 必须是管线的一步，不是收尾时顺手做的事。
--      做不到这一点，这条路严格劣于加约束。
--
--   附带：CTAS（CREATE TABLE AS SELECT）本身也写不进约束。
--   好处是列类型由 SELECT 表达式决定、不可能和转换逻辑脱节；
--   代价是要加约束只能事后 ALTER TABLE ... ALTER COLUMN ... SET NOT NULL。


-- [2.1] ⭐ 数据字典 —— 写一列之前先查这里
--   规矩：同名列 / 同义列必须同类型。出现过就抄，不要重新发明。
--   理由不是洁癖：Power BI 不允许在文本列和数字列之间建关系，
--   类型不一致的键到换源那天会直接连不上。
--
--   (a) 跨表出现的列（最容易写不一致）
--       CUSTOMER_ID        FACT_SALES · DIM_CUSTOMER                   NUMBER(38,0)
--       PRODUCT_ID         FACT_SALES · DIM_PRODUCT · PORT_INVENTORY   NUMBER(38,0)
--       PORT_ID            FACT_SALES · DIM_PORT    · PORT_INVENTORY   NUMBER(38,0)
--       USD_CNY_RATE       FACT_SALES · FACT_INDEX_PRICE               NUMBER(10,4)
--       INDEX_USD_PER_DMT / USD_PER_DMT  ⚠️ 名字不同、同一个量         NUMBER(18,2)
--       REGION / PROVINCE  DIM_CUSTOMER · DIM_PORT
--                          ⚠️ 一致性维度：两张表的取值集合必须是同一套
--
--   (b) 按"量的种类"分组（找同义列用这个）
--       吨数     TONNES_WET · STOCK_TONNES                     NUMBER(18,2)
--       金额     AMOUNT_RMB                                    NUMBER(18,2)
--       单价     PRICE_RMB_PER_WMT · INDEX_USD_PER_DMT
--                · USD_PER_DMT                                 NUMBER(18,2)
--       汇率     USD_CNY_RATE                                  NUMBER(10,4)
--       百分比   MOISTURE_PCT                                  NUMBER(5,2)
--                FE_CONTENT                                    NUMBER(4,1)
--                SIO2 · AL2O3                                  NUMBER(5,2)
--                P_CONTENT · S_CONTENT                         NUMBER(7,4)
--       天数     CREDIT_DAYS                                   NUMBER(3,0)
--       ID       一律                                          NUMBER(38,0)
--       文本     一律 VARCHAR（不写长度），且一律 TRIM
--
--   (c) 定 NUMBER(p,s) 的两条规则
--       ⭐ s（小数位）看【数据】—— 业务精确到哪一位。
--          人民币 2 位、汇率 4 位、化验单按报告精度。
--          ⚠️ 写窄了是【静默四舍五入】，不报错（写窄整数位才会报错，
--             上下不对称）。
--       ⭐ p（总位数）看【业务】—— 这个量最大可能是多少，
--          不是样本里最大的那个。化验百分比上限 100 → 整数位统一 3 位
--          → (4,1) / (5,2) / (7,4)，五列排在一起一眼看得出是同一类。
--       ID 放宽（数值大小无业务含义，收紧无收益）；业务度量收紧。
--       ⚠️ Snowflake 里 precision 不影响存储和性能 —— 写窄的唯一目的是
--          把"值域错误"降级成"转换失败"，好让 [2.9] 第 2 层抓到它。
--
--   (d) 日期一律 TRY_TO_DATE(col, 'YYYY-MM-DD')，显式格式串
--       ⚠️ 不要用 TRY_CAST 让 AUTO 去猜：TRY_CAST('02-Jan-26' AS DATE)
--          返回 0026-01-02 而不是 NULL —— Snowflake 的 AUTO 解析不做世纪
--          推断，而且【格式串写错时 TRY_TO_DATE 也不失败】，它会去凑一个解释。
--          这类错只有 [2.9] 第 3 层的【年份值域检查】抓得住：
--          行数对、总额对、转换失败计数全 0，唯独年份是公元 26 年。


-- [2.2] STG_FACT_SALES —— 成交明细，1,843 行
CREATE OR REPLACE TABLE IRON_ORE.STAGING.STG_FACT_SALES AS
SELECT SALE_ID,                                                 -- 本就是文本（SH2026...），不转
       TRY_TO_DATE ( SALE_DATE, 'YYYY-MM-DD' ) AS SALE_DATE,
       TRY_CAST ( CUSTOMER_ID       AS NUMBER(38,0) ) AS CUSTOMER_ID,
       TRY_CAST ( PRODUCT_ID        AS NUMBER(38,0) ) AS PRODUCT_ID,
       TRY_CAST ( PORT_ID           AS NUMBER(38,0) ) AS PORT_ID,
       TRY_CAST ( TONNES_WET        AS NUMBER(18,2) ) AS TONNES_WET,
       TRY_CAST ( MOISTURE_PCT      AS NUMBER(5,2)  ) AS MOISTURE_PCT,
       TRY_CAST ( PRICE_RMB_PER_WMT AS NUMBER(18,2) ) AS PRICE_RMB_PER_WMT,
       TRY_CAST ( AMOUNT_RMB        AS NUMBER(18,2) ) AS AMOUNT_RMB,   -- 钱必须定点，不能 FLOAT
       TRY_CAST ( INDEX_USD_PER_DMT AS NUMBER(18,2) ) AS INDEX_USD_PER_DMT,
       TRY_CAST ( USD_CNY_RATE      AS NUMBER(10,4) ) AS USD_CNY_RATE,
       TRIM ( SALESPERSON ) AS SALESPERSON
FROM IRON_ORE.RAW.FACT_SALES;
--   ⚠️ 列顺序刻意与 RAW 完全一致：六张表同序，肉眼对账快得多。
--      CTAS 按列名赋值所以顺序不影响正确性，但 INSERT INTO ... SELECT 是
--      【按位置】对齐的 —— 列名相同顺序不同时会把值灌进隔壁列且不报错。


-- [2.3] STG_DIM_CUSTOMER —— 客户维度，13 行
CREATE OR REPLACE TABLE IRON_ORE.STAGING.STG_DIM_CUSTOMER AS
SELECT TRY_CAST ( CUSTOMER_ID AS NUMBER(38,0) ) AS CUSTOMER_ID,
       TRIM ( CUSTOMER_NAME ) AS CUSTOMER_NAME,
       TRIM ( CUSTOMER_TYPE ) AS CUSTOMER_TYPE,                 -- 只应有 钢厂 / 贸易商
       TRIM ( REGION        ) AS REGION,                        -- 华东 8 / 华北 4 / 华中 1
       TRIM ( PROVINCE      ) AS PROVINCE,
       TRY_CAST ( CREDIT_DAYS AS NUMBER(3,0) ) AS CREDIT_DAYS
FROM IRON_ORE.RAW.DIM_CUSTOMER;
--   CREDIT_DAYS 用 (3,0) 不用 (2,0)：90 天、120 天账期在大宗贸易里真实存在，
--   (2,0) 上限 99 会把【合法】业务值挡成 NULL。
--   ⭐ 类型挡"数量级荒唐"，值域检查挡"业务上少见" —— 后者会告诉你是哪一行、
--      原值多少；类型只会给你一个 NULL，而 TRY_CAST 挡掉的原值只能回 RAW 层查。


-- [2.4] STG_DIM_PORT —— 港口维度，8 行
CREATE OR REPLACE TABLE IRON_ORE.STAGING.STG_DIM_PORT AS
SELECT TRY_CAST ( PORT_ID AS NUMBER(38,0) ) AS PORT_ID,
       TRIM ( PORT_NAME    ) AS PORT_NAME,
       TRIM ( PORT_NAME_EN ) AS PORT_NAME_EN,
       TRIM ( PROVINCE     ) AS PROVINCE,
       TRIM ( REGION       ) AS REGION
FROM IRON_ORE.RAW.DIM_PORT;


-- [2.5] STG_DIM_PRODUCT —— 矿种维度 + 品位化验值，7 行
CREATE OR REPLACE TABLE IRON_ORE.STAGING.STG_DIM_PRODUCT AS
SELECT TRY_CAST ( PRODUCT_ID AS NUMBER(38,0) ) AS PRODUCT_ID,
       TRIM ( PRODUCT_NAME    ) AS PRODUCT_NAME,
       TRIM ( PRODUCT_NAME_EN ) AS PRODUCT_NAME_EN,
       TRIM ( PRODUCT_TYPE    ) AS PRODUCT_TYPE,
       TRY_CAST ( FE_CONTENT AS NUMBER(4,1) ) AS FE_CONTENT,    -- 含铁量%，报 1 位
       TRY_CAST ( SIO2       AS NUMBER(5,2) ) AS SIO2,          -- 二氧化硅%，报 2 位
       TRY_CAST ( AL2O3      AS NUMBER(5,2) ) AS AL2O3,         -- 三氧化二铝%
       TRY_CAST ( P_CONTENT  AS NUMBER(7,4) ) AS P_CONTENT,     -- 磷%，报 4 位
       TRY_CAST ( S_CONTENT  AS NUMBER(7,4) ) AS S_CONTENT      -- 硫%，报 4 位
FROM IRON_ORE.RAW.DIM_PRODUCT;
--   五个化验列整数位统一 3（百分比上限 100），只有小数位按各自报告精度不同。
--   业务含义：IODEX 指数的基准是 62% Fe，高于 62 卖溢价、低于打折扣 ——
--   这就是维度表要存化验值的原因。


-- [2.6] STG_FACT_INDEX_PRICE —— 指数价格，一行 = 一个工作日，434 行
CREATE OR REPLACE TABLE IRON_ORE.STAGING.STG_FACT_INDEX_PRICE AS
SELECT TRY_TO_DATE ( PRICE_DATE, 'YYYY-MM-DD' ) AS PRICE_DATE,
       TRIM ( INDEX_NAME ) AS INDEX_NAME,                       -- 目前只有 IODEX 62% Fe CFR China
       TRY_CAST ( USD_PER_DMT  AS NUMBER(18,2) ) AS USD_PER_DMT,
       TRY_CAST ( USD_CNY_RATE AS NUMBER(10,4) ) AS USD_CNY_RATE
FROM IRON_ORE.RAW.FACT_INDEX_PRICE;
--   INDEX_NAME 当前只有一个值，但保留：BHP 的报表大概率要同时看普氏 / MB / SGX。
--   ⚠️ 加第二个指数那天，唯一键从 (PRICE_DATE) 变成 (INDEX_NAME, PRICE_DATE)，
--      所有按日期 JOIN 的查询会【悄悄翻倍】。所以 [2.9] 的唯一性检查现在
--      就按组合键写 —— 今天与单列等价，将来自动正确。
--   ⚠️ USD_CNY_RATE 这一列 FACT_SALES 里也有一份。两份对不对得上、
--      以谁为准，留给 [3] MART 回答。


-- [2.7] STG_FACT_PORT_INVENTORY —— 港口库存周快照，4,872 行
CREATE OR REPLACE TABLE IRON_ORE.STAGING.STG_FACT_PORT_INVENTORY AS
SELECT TRY_TO_DATE ( SNAPSHOT_DATE, 'YYYY-MM-DD' ) AS SNAPSHOT_DATE,
       TRY_CAST ( PORT_ID      AS NUMBER(38,0) ) AS PORT_ID,
       TRY_CAST ( PRODUCT_ID   AS NUMBER(38,0) ) AS PRODUCT_ID,
       TRY_CAST ( STOCK_TONNES AS NUMBER(18,2) ) AS STOCK_TONNES
FROM IRON_ORE.RAW.FACT_PORT_INVENTORY;
--   ⭐ 粒度：一行 = 一个日期 × 一个港口 × 一个矿种。
--      87 个周五 × 8 港 × 7 矿种 = 4,872，网格恰好满（见 [2.9]）。
--   ⭐ 这是【存量】不是流量：按时间求和没有意义（同一批矿会被数 N 次，
--      11-24 在 Power BI 里实测总计偏大约 88 倍且不报错）。
--      所以 STOCK_TONNES 的下限是 0 而不是 >0 —— 某港某周卖空了就是 0，
--      零是一个真实的观测值，不是缺失。


-- [2.8] 拒绝表 —— 预留，脏数据实操之后写
--   目的：把【转换失败的行】连同原始文本一起记录下来，而不是只数个数。
--   模式：
--     CREATE OR REPLACE TABLE IRON_ORE.STAGING.REJECT_<表> AS
--     SELECT *, '<列> 转换失败' AS REJECT_REASON, CURRENT_TIMESTAMP() AS REJECTED_AT
--     FROM IRON_ORE.RAW.<表>
--     WHERE TRY_CAST ( <列> AS <类型> ) IS NULL
--       AND <列> IS NOT NULL;            -- ⭐ 这一句不能少
--   ⭐ 少了最后一句，"本来就空"会被当成"转换失败"。这两件事完全不同：
--      前者是上游没这个数据（正常），后者是上游有数据但你读不懂它（要去看原值）。
--   ⚠️ 绝不可以用 WHERE TRY_CAST(...) IS NOT NULL 把失败行过滤掉了事 ——
--      那是 Power Query "Remove Errors" 的 SQL 版：看起来干净，代价是
--      那些行人间蒸发、对账差一截而你不知道差在哪。


-- [2.9] STAGING 层验收 —— 一个结果集，一屏看完
--   设计：每一行是【表 · 检查项 · 实际 · 期望】，STATUS 列全 OK 就通过。
--   为什么压成一个 UNION ALL 而不是每张表后面跟一段：
--     Snowsight 从上往下跑整个脚本时只显示【最后一个】结果集，分散的验收
--     会被刷掉，等于白跑。延续 [1.9] 的做法。
--   为什么大部分期望值是 0：差值形式（实际 − 应有）比"两个数并排"好读，
--     扫一眼全 0 就通过，不用逐项心算。
--
--   三层的含义（顺序不能乱）：
--     1 行数/总额  —— 转换没丢行、没改变业务事实
--     2 转换失败   —— TRY_CAST 转不动会给 NULL
--     3 值域/唯一  —— 转成功了但值荒唐 / 主键重复
--   ⚠️ 第 2 层过了第 3 层才可信：任一列为 NULL 时 NULL 参与的比较是 unknown，
--      COUNT_IF 不会把它数进去，第 3 层会【静默放过】那一行。
--
--   ⭐ 还有一类检查这里做不了，必须在转换【之前】在 RAW 上做（侦察）：
--      NULL 还是空字符串（转换后都是 NULL，不可区分）、前后空格（加了 TRIM
--      之后这里查必然是 0 —— 不是数据干净，是刚被抹平）、前导零。
WITH IDX_GAP AS (
    SELECT DATEDIFF ( 'day', LAG ( PRICE_DATE ) OVER ( ORDER BY PRICE_DATE ), PRICE_DATE ) AS GAP
    FROM IRON_ORE.STAGING.STG_FACT_INDEX_PRICE
),
INV_DATES AS (
    SELECT DISTINCT SNAPSHOT_DATE AS D FROM IRON_ORE.STAGING.STG_FACT_PORT_INVENTORY
),
INV_GAP AS (
    SELECT DATEDIFF ( 'day', LAG ( D ) OVER ( ORDER BY D ), D ) AS GAP FROM INV_DATES
),
CHECKS AS (

-- ---- FACT_SALES ------------------------------------------------------------
SELECT 'FACT_SALES' AS TBL, '1 行数' AS CHK, COUNT(*) AS ACTUAL, 1843 AS EXPECTED
FROM IRON_ORE.STAGING.STG_FACT_SALES
UNION ALL SELECT 'FACT_SALES', '1 总额对账', SUM ( AMOUNT_RMB ), 27106012244.79
FROM IRON_ORE.STAGING.STG_FACT_SALES
UNION ALL SELECT 'FACT_SALES', '2 转换失败',
       COUNT_IF ( SALE_DATE IS NULL ) + COUNT_IF ( CUSTOMER_ID IS NULL )
     + COUNT_IF ( PRODUCT_ID IS NULL ) + COUNT_IF ( PORT_ID IS NULL )
     + COUNT_IF ( TONNES_WET IS NULL ) + COUNT_IF ( MOISTURE_PCT IS NULL )
     + COUNT_IF ( PRICE_RMB_PER_WMT IS NULL ) + COUNT_IF ( AMOUNT_RMB IS NULL )
     + COUNT_IF ( INDEX_USD_PER_DMT IS NULL ) + COUNT_IF ( USD_CNY_RATE IS NULL ), 0
FROM IRON_ORE.STAGING.STG_FACT_SALES
UNION ALL SELECT 'FACT_SALES', '3 值域',
       COUNT_IF ( YEAR ( SALE_DATE ) NOT IN ( 2025, 2026 ) )   -- ⭐ 唯一能抓住 0026-01-02 的检查
     + COUNT_IF ( AMOUNT_RMB   <= 0 )                          -- 流量：成交了，金额不可能是 0
     + COUNT_IF ( TONNES_WET   <= 0 )
     + COUNT_IF ( MOISTURE_PCT NOT BETWEEN 0 AND 20 ), 0
FROM IRON_ORE.STAGING.STG_FACT_SALES
UNION ALL SELECT 'FACT_SALES', '3 主键唯一', COUNT(*) - COUNT ( DISTINCT SALE_ID ), 0
FROM IRON_ORE.STAGING.STG_FACT_SALES

-- ---- DIM_CUSTOMER ----------------------------------------------------------
UNION ALL SELECT 'DIM_CUSTOMER', '1 行数', COUNT(*), 13 FROM IRON_ORE.STAGING.STG_DIM_CUSTOMER
UNION ALL SELECT 'DIM_CUSTOMER', '2 转换失败',
       COUNT_IF ( CUSTOMER_ID IS NULL ) + COUNT_IF ( CREDIT_DAYS IS NULL ), 0
FROM IRON_ORE.STAGING.STG_DIM_CUSTOMER
UNION ALL SELECT 'DIM_CUSTOMER', '3 值域',
       COUNT_IF ( CREDIT_DAYS NOT BETWEEN 15 AND 60 )
     + COUNT_IF ( CUSTOMER_TYPE NOT IN ( '钢厂', '贸易商' ) )  -- 固定取值：冒出第三个就是上游改了东西
     + COUNT_IF ( REGION NOT IN ( '华东', '华北', '华中' ) ), 0
FROM IRON_ORE.STAGING.STG_DIM_CUSTOMER
UNION ALL SELECT 'DIM_CUSTOMER', '3 主键唯一', COUNT(*) - COUNT ( DISTINCT CUSTOMER_ID ), 0
FROM IRON_ORE.STAGING.STG_DIM_CUSTOMER

-- ---- DIM_PORT --------------------------------------------------------------
UNION ALL SELECT 'DIM_PORT', '1 行数', COUNT(*), 8 FROM IRON_ORE.STAGING.STG_DIM_PORT
UNION ALL SELECT 'DIM_PORT', '2 转换失败', COUNT_IF ( PORT_ID IS NULL ), 0
FROM IRON_ORE.STAGING.STG_DIM_PORT
UNION ALL SELECT 'DIM_PORT', '3 主键唯一', COUNT(*) - COUNT ( DISTINCT PORT_ID ), 0
FROM IRON_ORE.STAGING.STG_DIM_PORT
UNION ALL SELECT 'DIM_PORT', '3 层级一致', COUNT(*), 0
FROM ( SELECT PROVINCE FROM IRON_ORE.STAGING.STG_DIM_PORT
       GROUP BY PROVINCE HAVING COUNT ( DISTINCT REGION ) > 1 )
       -- ⭐ 函数依赖：同一个省必须永远属于同一个区域。
       --    山东若一行写华东、一行写华北，按区域汇总的报表会把它拆到两行，
       --    总额不变、不报错，但每个区域的数都错。

-- ---- DIM_PRODUCT -----------------------------------------------------------
UNION ALL SELECT 'DIM_PRODUCT', '1 行数', COUNT(*), 7 FROM IRON_ORE.STAGING.STG_DIM_PRODUCT
UNION ALL SELECT 'DIM_PRODUCT', '2 转换失败',
       COUNT_IF ( PRODUCT_ID IS NULL ) + COUNT_IF ( FE_CONTENT IS NULL )
     + COUNT_IF ( SIO2 IS NULL ) + COUNT_IF ( AL2O3 IS NULL )
     + COUNT_IF ( P_CONTENT IS NULL ) + COUNT_IF ( S_CONTENT IS NULL ), 0
FROM IRON_ORE.STAGING.STG_DIM_PRODUCT
UNION ALL SELECT 'DIM_PRODUCT', '3 值域',
       COUNT_IF ( FE_CONTENT NOT BETWEEN 0 AND 100 )
     + COUNT_IF ( SIO2       NOT BETWEEN 0 AND 100 )
     + COUNT_IF ( AL2O3      NOT BETWEEN 0 AND 100 )
     + COUNT_IF ( P_CONTENT  NOT BETWEEN 0 AND 100 )
     + COUNT_IF ( S_CONTENT  NOT BETWEEN 0 AND 100 )
     + COUNT_IF ( FE_CONTENT + SIO2 + AL2O3 + P_CONTENT + S_CONTENT > 100 ), 0
       -- ⭐ 最后一条是全脚本唯一一个"只有懂铁矿石的人才写得出"的检查：
       --    五种成分的百分比之和不可能超过 100%（其余是与铁结合的氧、水分、微量元素）。
       -- ⚠️ 它有个静默漏洞：任一列为 NULL → 和为 NULL → NULL > 100 是 unknown
       --    → COUNT_IF 不计。靠上面第 2 层保证没有 NULL 才成立。
FROM IRON_ORE.STAGING.STG_DIM_PRODUCT
UNION ALL SELECT 'DIM_PRODUCT', '3 主键唯一', COUNT(*) - COUNT ( DISTINCT PRODUCT_ID ), 0
FROM IRON_ORE.STAGING.STG_DIM_PRODUCT

-- ---- FACT_INDEX_PRICE ------------------------------------------------------
UNION ALL SELECT 'FACT_INDEX_PRICE', '1 行数', COUNT(*), 434 FROM IRON_ORE.STAGING.STG_FACT_INDEX_PRICE
UNION ALL SELECT 'FACT_INDEX_PRICE', '2 转换失败',
       COUNT_IF ( PRICE_DATE IS NULL ) + COUNT_IF ( USD_PER_DMT IS NULL )
     + COUNT_IF ( USD_CNY_RATE IS NULL ), 0
FROM IRON_ORE.STAGING.STG_FACT_INDEX_PRICE
UNION ALL SELECT 'FACT_INDEX_PRICE', '3 值域',
       COUNT_IF ( YEAR ( PRICE_DATE ) NOT IN ( 2025, 2026 ) )
     + COUNT_IF ( USD_PER_DMT  NOT BETWEEN 20 AND 400 )   -- 指数历史区间约 $40–230，留余量
     + COUNT_IF ( USD_CNY_RATE NOT BETWEEN 5 AND 10 ), 0
FROM IRON_ORE.STAGING.STG_FACT_INDEX_PRICE
UNION ALL SELECT 'FACT_INDEX_PRICE', '3 组合键唯一',
       COUNT(*) - COUNT ( DISTINCT INDEX_NAME || '|' || PRICE_DATE ), 0
       -- ⚠️ 中间的 '|' 不能省：否则 'AB'+'1' 和 'A'+'B1' 会拼成同一串，
       --    两条不同记录被判成重复。
FROM IRON_ORE.STAGING.STG_FACT_INDEX_PRICE
UNION ALL SELECT 'FACT_INDEX_PRICE', '3 日期间隔', COUNT_IF ( GAP NOT IN ( 1, 3 ) ), 0
       -- 只去双休：gap=1 是平日，gap=3 是周一接周五。
       -- ⚠️ 真实的普氏数据按【新加坡工作日】发布，一年十来天节假日不发布，
       --    20 个月该缺 15–20 个工作日。这份合成数据缺 0 个（连元旦都有价），
       --    所以这条检查在真实数据上会报一堆 gap>3，而那些大多是【对的】。
       --    到岗后要靠 dim_date 的 is_trading_day 列才分得清"该缺"和"真丢"。
FROM IDX_GAP WHERE GAP IS NOT NULL

-- ---- FACT_PORT_INVENTORY ---------------------------------------------------
UNION ALL SELECT 'FACT_PORT_INVENTORY', '1 行数', COUNT(*), 4872 FROM IRON_ORE.STAGING.STG_FACT_PORT_INVENTORY
UNION ALL SELECT 'FACT_PORT_INVENTORY', '1 总量对账', ROUND ( SUM ( STOCK_TONNES ) ), 2339417586
       -- ⭐ 外部对账：这个数来自 11-24 在 Power BI 里算的 Average Stock
       --    （26,889,857.31 × 87 个周五）。它证明的不只是"我没改坏"，
       --    而是【Snowflake 里的数和 Power BI 里的数是同一个】——
       --    正是 [3] 之后换源时必须保持不变的基准。
FROM IRON_ORE.STAGING.STG_FACT_PORT_INVENTORY
UNION ALL SELECT 'FACT_PORT_INVENTORY', '2 转换失败',
       COUNT_IF ( SNAPSHOT_DATE IS NULL ) + COUNT_IF ( PORT_ID IS NULL )
     + COUNT_IF ( PRODUCT_ID IS NULL ) + COUNT_IF ( STOCK_TONNES IS NULL ), 0
FROM IRON_ORE.STAGING.STG_FACT_PORT_INVENTORY
UNION ALL SELECT 'FACT_PORT_INVENTORY', '3 值域',
       COUNT_IF ( YEAR ( SNAPSHOT_DATE ) NOT IN ( 2025, 2026 ) )
     + COUNT_IF ( STOCK_TONNES < 0 )                      -- 存量：0 是真实观测值，不是缺失
     + COUNT_IF ( DAYNAME ( SNAPSHOT_DATE ) <> 'Fri' ), 0 -- 快照固定在周五
FROM IRON_ORE.STAGING.STG_FACT_PORT_INVENTORY
UNION ALL SELECT 'FACT_PORT_INVENTORY', '3 组合键唯一',
       COUNT(*) - COUNT ( DISTINCT SNAPSHOT_DATE || '|' || PORT_ID || '|' || PRODUCT_ID ), 0
FROM IRON_ORE.STAGING.STG_FACT_PORT_INVENTORY
UNION ALL SELECT 'FACT_PORT_INVENTORY', '3 网格完整',
       COUNT(*) - COUNT ( DISTINCT SNAPSHOT_DATE ) * COUNT ( DISTINCT PORT_ID ) * COUNT ( DISTINCT PRODUCT_ID ), 0
       -- ⭐ 粒度 = 日期 × 港口 × 矿种 → 三者个数相乘应等于总行数（87×8×7=4872）。
       --    唯一性和完整性是两件事，必须一起查：
       --      唯一 + 行数对 = 网格恰好满
       --      唯一 + 行数少 = 有洞
       --      不唯一 + 行数对 = 既有重复又有洞（总数看起来完全正常，最阴险）
FROM IRON_ORE.STAGING.STG_FACT_PORT_INVENTORY
UNION ALL SELECT 'FACT_PORT_INVENTORY', '3 快照间隔', COUNT_IF ( GAP <> 7 ), 0
       -- 降维版：网格已证明是满的 → 每个 (港口,矿种) 都有且只有那 87 个日期
       -- → 只查 87 个不重复日期即可，等价于查全部 56 条序列，计算量 1/56。
       -- ⚠️ 这个简化依赖上一行的"网格完整"成立。换一批数据要重新证明。
FROM INV_GAP WHERE GAP IS NOT NULL

)
SELECT TBL, CHK, ACTUAL, EXPECTED,
       IFF ( ACTUAL = EXPECTED, 'OK', '*** FAIL ***' ) AS STATUS
FROM CHECKS
ORDER BY TBL, CHK;



-- ############################################################################
-- [3] MART —— 星型模型（待写）
-- ############################################################################
-- 计划：fact_sales + 4 张维度表 + dim_date，未知成员 -1，供 Power BI 换源。
-- ⚠️ 换源后 Power BI 里列名会是大写（AMOUNT_RMB），需在 Power Query 里统一改回
--    小写，否则现有 37 个度量值会集体报错（它们全引用小写列名）。见 [1.0](c)。
