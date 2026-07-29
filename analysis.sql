-- =====================================================================
-- поиск аномалий в финансово-экономических данных (500 компаний, 2023-2025)
-- =====================================================================

CREATE OR REPLACE TABLE t AS
SELECT * FROM read_csv_auto('test_dataset.csv');

-- =====================================================================
-- 0. Качество данных
-- =====================================================================

-- 0.1 Тождества отчётности. Ожидание: 0 нарушений
SELECT
    SUM(CASE WHEN revenue - cost_of_goods <> gross_profit  THEN 1 ELSE 0 END) AS bad_gross,
    SUM(CASE WHEN gross_profit - opex <> operating_profit THEN 1 ELSE 0 END) AS bad_operating,
    SUM(CASE WHEN revenue <= 0 OR headcount <= 0 THEN 1 ELSE 0 END)           AS bad_base
FROM t;

-- 0.2 Строки, где чистая прибыль выше операционной: возможно только если
-- налог посчитан от отрицательной базы. 
SELECT company_id, year, operating_profit, net_profit
FROM t
WHERE net_profit > operating_profit
ORDER BY company_id, year;

-- 0.3 Контрольная цифра ИНН (10 знаков). Если доля валидных близка к 10-11%
-- (вероятность случайного совпадения), идентификаторы сгенерированы случайно
WITH inn AS (SELECT DISTINCT company_id, CAST(inn AS VARCHAR) AS s FROM t)
SELECT
    COUNT(*) AS companies,
    SUM(CASE WHEN
        ((2*CAST(s[1] AS INT) + 4*CAST(s[2] AS INT) + 10*CAST(s[3] AS INT)
        + 3*CAST(s[4] AS INT) + 5*CAST(s[5] AS INT) +  9*CAST(s[6] AS INT)
        + 4*CAST(s[7] AS INT) + 6*CAST(s[8] AS INT) +  8*CAST(s[9] AS INT)) % 11) % 10
        = CAST(s[10] AS INT)
    THEN 1 ELSE 0 END) AS inn_valid
FROM inn;

-- =====================================================================
-- 1. Отраслевые ориентиры для сравнения
-- =====================================================================
CREATE OR REPLACE VIEW bench AS
SELECT okved_section,
       COUNT(DISTINCT company_id)                              AS companies,
       MEDIAN(taxes_paid * 1.0 / revenue)                      AS tax_burden_med,
       MEDIAN(net_profit * 1.0 / revenue)                      AS net_margin_med,
       MEDIAN(payroll_fund * 1.0 / headcount / 12)             AS salary_month_med,
       MEDIAN(revenue * 1.0 / headcount)                       AS rev_per_head_med
FROM t
GROUP BY okved_section;

SELECT * FROM bench ORDER BY tax_burden_med;

-- =====================================================================
-- П1. Гипотеза: аномально низкая налоговая нагрузка при быстром росте выручки
-- Порог: средняя нагрузка за 3 года ниже 2%, кратно ниже медиан из блока 1
-- =====================================================================
CREATE OR REPLACE VIEW p1 AS
WITH c AS (
    SELECT company_id,
           ANY_VALUE(okved_section)                       AS okved_section,
           ANY_VALUE(region)                              AS region,
           AVG(taxes_paid * 1.0 / revenue)                AS tb_avg,
           MAX(CASE WHEN year = 2023 THEN revenue END)    AS rev23,
           MAX(CASE WHEN year = 2025 THEN revenue END)    AS rev25
    FROM t GROUP BY company_id
)
SELECT c.*, b.tax_burden_med,
       ROUND(rev25 * 1.0 / rev23, 2)          AS growth_x,
       ROUND(b.tax_burden_med / c.tb_avg, 1)  AS underpay_x
FROM c JOIN bench b USING (okved_section)
WHERE c.tb_avg < 0.02
ORDER BY rev25 DESC;

SELECT * FROM p1;

-- Оценка недоплаты: (медиана отрасли - факт) * выручка, по каждому году
SELECT ROUND(SUM((b.tax_burden_med - t.taxes_paid * 1.0 / t.revenue) * t.revenue) / 1e9, 2)
       AS underpayment_bln
FROM t
JOIN bench b USING (okved_section)
WHERE t.company_id IN (SELECT company_id FROM p1);

-- =====================================================================
-- П2. Дивиденды при отсутствии источника: выплаты при накопленном убытке
-- или существенно выше накопленной чистой прибыли за 3 года
-- =====================================================================
SELECT company_id,
       ANY_VALUE(okved_section)              AS okved_section,
       ROUND(SUM(net_profit)     / 1e6, 1)   AS np_3y_mln,
       ROUND(SUM(dividends_paid) / 1e6, 1)   AS div_3y_mln
FROM t
GROUP BY company_id
HAVING SUM(dividends_paid) > 0
   AND (SUM(net_profit) <= 0 OR SUM(dividends_paid) > SUM(net_profit))
ORDER BY div_3y_mln DESC;

-- =====================================================================
-- П3. Фиктивная численность: 1-3 сотрудника при выручке в сотни млн и млрд
-- =====================================================================
SELECT company_id,
       ANY_VALUE(okved_section)                        AS okved_section,
       ANY_VALUE(region)                               AS region,
       ROUND(AVG(headcount), 1)                        AS headcount_avg,
       ROUND(AVG(revenue) / 1e6, 1)                    AS revenue_avg_mln,
       ROUND(AVG(revenue * 1.0 / headcount) / 1e6, 0)  AS rev_per_head_mln
FROM t
GROUP BY company_id
HAVING AVG(headcount) <= 3 AND AVG(revenue) > 5e8
ORDER BY rev_per_head_mln DESC;

-- =====================================================================
-- П4. Группы связанных лиц: один учредитель или один адрес на много организаций
-- =====================================================================
-- 4.1 Учредители с несколькими юрлицами
SELECT founder_id, COUNT(DISTINCT company_id) AS companies,
       COUNT(DISTINCT region)                 AS regions,
       COUNT(DISTINCT address_hash)           AS addresses
FROM t
GROUP BY founder_id
HAVING COUNT(DISTINCT company_id) > 1
ORDER BY companies DESC;

-- 4.2 Адреса массовой регистрации: один адрес, разные регионы
SELECT address_hash, COUNT(DISTINCT company_id) AS companies,
       COUNT(DISTINCT region)                   AS regions
FROM t
GROUP BY address_hash
HAVING COUNT(DISTINCT company_id) > 2
ORDER BY companies DESC;

-- 4.3 Дробление: суммарная выручка каждой группы из 4.1 против лимитов УСН
-- по доходу 
WITH grp AS (
    SELECT founder_id
    FROM t GROUP BY founder_id
    HAVING COUNT(DISTINCT company_id) > 2
)
SELECT t.founder_id, t.year,
       ROUND(SUM(t.revenue) / 1e6, 1) AS group_revenue_mln,
       ROUND(SUM(t.revenue) / 1e6
             / CASE t.year WHEN 2023 THEN 251.4
                           WHEN 2024 THEN 265.8
                           ELSE 450.0 END * 100, 1) AS pct_of_usn_limit
FROM t JOIN grp USING (founder_id)
GROUP BY t.founder_id, t.year
-- интересны группы, держащиеся вплотную под лимитом (около 100% снизу)
ORDER BY ABS(100 - pct_of_usn_limit);

-- =====================================================================
-- П5. Гипотеза: синхронная динамика по связкам регион + отрасль. Если падают
-- все компании связки при росте выборки в целом, это внешние
-- (экономический сигнал), а не индивидуальные схемы
-- =====================================================================
WITH d AS (
    SELECT company_id, okved_section, region,
           MAX(CASE WHEN year = 2024 THEN revenue END) AS r24,
           MAX(CASE WHEN year = 2025 THEN revenue END) AS r25
    FROM t GROUP BY company_id, okved_section, region
)
SELECT region, okved_section,
       COUNT(*)                                     AS companies,
       SUM(CASE WHEN r25 < r24 THEN 1 ELSE 0 END)   AS falling,
       ROUND(AVG(r25 * 1.0 / r24 - 1) * 100, 1)     AS yoy2025_avg_pct
FROM d
GROUP BY region, okved_section
HAVING COUNT(*) >= 3
ORDER BY yoy2025_avg_pct
LIMIT 15;

-- Детализация по лидеру антирейтинга:
-- та же отрасль в остальных регионах, чтобы исключить общеотраслевой спад
WITH d AS (
    SELECT company_id, okved_section, region,
           MAX(CASE WHEN year = 2024 THEN revenue END) AS r24,
           MAX(CASE WHEN year = 2025 THEN revenue END) AS r25
    FROM t GROUP BY company_id, okved_section, region
)
SELECT region,
       COUNT(*)                                 AS companies,
       ROUND(AVG(r25 * 1.0 / r24 - 1) * 100, 1) AS yoy2025_avg_pct
FROM d
WHERE okved_section = 'Лесозаготовка'
GROUP BY region
ORDER BY yoy2025_avg_pct;

-- Медиана динамики 2025 по всей выборке, для сравнения
WITH d AS (
    SELECT company_id,
           MAX(CASE WHEN year = 2024 THEN revenue END) AS r24,
           MAX(CASE WHEN year = 2025 THEN revenue END) AS r25
    FROM t GROUP BY company_id
)
SELECT ROUND(MEDIAN(r25 * 1.0 / r24 - 1) * 100, 1) AS yoy2025_median_pct FROM d;

-- =====================================================================
-- 6. Дополнительные гипотезы
-- =====================================================================
-- 6.1 Зарплаты ниже МРОТ: минимальная расчётная зарплата по выборке
SELECT ROUND(MIN(payroll_fund * 1.0 / headcount / 12), 0) AS min_salary_month
FROM t;

-- 6.2 Отдельные компании в узкой полосе под лимитами УСН
-- (дополнение к групповой проверке 4.3)
SELECT year,
       SUM(CASE WHEN revenue BETWEEN 240e6 AND 266e6 THEN 1 ELSE 0 END) AS near_265,
       SUM(CASE WHEN revenue BETWEEN 430e6 AND 451e6 THEN 1 ELSE 0 END) AS near_450
FROM t GROUP BY year ORDER BY year;
