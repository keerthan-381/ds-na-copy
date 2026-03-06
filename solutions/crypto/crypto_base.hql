SET hive.execution.engine=tez;
SET hive.vectorized.execution.enabled=true;
SET hive.exec.dynamic.partition=true;
SET hive.exec.dynamic.partition.mode=nonstrict;
SET hive.exec.max.dynamic.partitions=1000;
SET hive.cbo.enable=true;

-- Define variables for run date (usually passed via workflow scheduler like Airflow)
SET hivevarprocess_date='2023-10-27';

-- 2. DDL ENSURE TARGET TABLE EXISTS
-- Using ORC for high compression and fast read speeds
CREATE TABLE IF NOT EXISTS analytics.crypto_daily_signals (
    tx_hash             STRING,
    block_number        BIGINT,
    sender_address      STRING,
    receiver_address    STRING,
    token_symbol        STRING,
    usd_amount          DECIMAL(18,2),
    gas_fee_usd         DECIMAL(18,2),
    sector_category     STRING,
    signal_tags         ARRAYSTRING -- Stores multiple filter hits
)
PARTITIONED BY (dt STRING)
STORED AS ORC
TBLPROPERTIES (orc.compress=SNAPPY);

-- 3. EXECUTION LOGIC
INSERT OVERWRITE TABLE analytics.crypto_daily_signals PARTITION (dt)

WITH 
-- CTE 1 Get Token Prices for the specific date (Deduplicated)
daily_prices AS (
    SELECT 
        token_address,
        price_usd,
        symbol,
        category -- e.g., 'DeFi', 'Layer1', 'Stablecoin', 'Gaming'
    FROM ref_data.token_market_data
    WHERE dt = ${hivevarprocess_date}
),

-- CTE 2 Raw Transactions with Partition Pruning
-- Filter Set A Basic Validity & Time
raw_tx AS (
    SELECT 
        t.tx_hash,
        t.block_number,
        t.from_address,
        t.to_address,
        t.token_address,
        t.value_raw,
        t.gas_price,
        t.gas_used,
        t.status
    FROM raw_chain.transactions t
    WHERE t.dt = ${hivevarprocess_date}
      AND t.status = 1 -- Only successful transactions
      AND t.value_raw  0 -- Filter out zero value transfers
),

-- CTE 3 Enrichment & Calculation
enriched_tx AS (
    SELECT 
        t.tx_hash,
        t.block_number,
        t.from_address,
        t.to_address,
        p.symbol,
        p.category,
        -- Calculate USD Value (handling decimals, assuming 18 for simplicity, usually requires join on decimals)
        (t.value_raw  pow(10, 18))  p.price_usd AS usd_amount,
        -- Calculate Gas Fee in USD (assuming ETH price is available or joined separately)
        ((t.gas_price  t.gas_used)  pow(10, 18))  2000 AS gas_fee_usd -- Hardcoded ETH price for example
    FROM raw_tx t
    JOIN daily_prices p ON t.token_address = p.token_address
)

-- 4. FINAL SELECTION WITH MULTI-SET FILTERING
SELECT 
    tx_hash,
    block_number,
    from_address AS sender_address,
    to_address AS receiver_address,
    symbol AS token_symbol,
    CAST(usd_amount AS DECIMAL(18,2)) AS usd_amount,
    CAST(gas_fee_usd AS DECIMAL(18,2)) AS gas_fee_usd,
    COALESCE(category, 'Uncategorized') AS sector_category,
    
    -- Filter Set B Complex Tagging Logic
    -- Instead of excluding rows, we tag them to allow downstream analysis of multiple segments
    array_distinct(array(
        CASE WHEN usd_amount = 1000000 THEN 'WHALE_ALERT' ELSE NULL END,
        CASE WHEN usd_amount = 100000 AND category = 'Stablecoin' THEN 'HIGH_VOL_STABLE' ELSE NULL END,
        CASE WHEN gas_fee_usd  100 THEN 'HIGH_GAS_SPENDER' ELSE NULL END,
        CASE WHEN category = 'Gaming' AND usd_amount  1000 THEN 'GAMING_WHALE' ELSE NULL END
    )) AS signal_tags,
    
    -- Dynamic Partition Column
    ${hivevarprocess_date} AS dt

FROM enriched_tx

-- Filter Set C Global Thresholds (Noise Reduction)
-- We only want to store data that meets at least ONE of our interest criteria
WHERE 
    usd_amount = 10000 -- Minimum $10k volume
    OR gas_fee_usd = 50 -- Or unusually high gas
    OR category IN ('DeFi', 'Layer2'); -- Or specific sectors of interest