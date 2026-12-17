-- А.1. Свойства товаров и группы покупок
BEGIN TRANSACTION;

UPDATE item_properties
SET property = CASE property
    WHEN '888' THEN 'brand'
    WHEN '790' THEN 'price'
    WHEN '227' THEN 'color'
END
WHERE property IN ('888', '790', '227');

UPDATE item_properties
SET value = NULLIF(TRIM(value), '')
WHERE TRIM(value) = '';

ALTER TABLE transactions ADD COLUMN IF NOT EXISTS amount_segment VARCHAR;

UPDATE transactions
SET amount_segment = CASE
    WHEN total_amount IS NULL THEN NULL
    WHEN total_amount < 500 THEN 'small'
    WHEN total_amount <= 2000 THEN 'medium'
    ELSE 'large'
END;

-- А.2. События, история посетителя и дерево категорий
-- Номер заказа может повторяться. Для события покупки сверяем также покупателя и время.
CREATE OR REPLACE VIEW vw_events_wide AS
SELECT e.timestamp AS event_ts, e.event, e.visitorid, e.itemid, e.transactionid,
       u.country, u.age_band, p.category_id, p.brand, p.product_name,
       t.total_amount AS transaction_amount, t.amount_segment, s.session_id, s.device
FROM events e
LEFT JOIN users u ON u.visitor_id = e.visitorid
LEFT JOIN products p ON p.item_id = e.itemid
LEFT JOIN transactions t ON t.transaction_id = e.transactionid
                        AND t.visitor_id = e.visitorid
                        AND t.timestamp = e.timestamp
LEFT JOIN sessions s ON s.visitor_id = e.visitorid
                    AND e.timestamp BETWEEN s.start_ts AND s.end_ts;

-- Покупки суммируем до соединения с событиями, чтобы сохранить сумму каждого заказа.
CREATE OR REPLACE VIEW vw_user_lifetime AS
WITH activity AS (
    SELECT visitorid, MIN(timestamp) AS first_event, MAX(timestamp) AS last_event
    FROM events
    GROUP BY visitorid
), orders AS (
    SELECT visitor_id, COUNT(DISTINCT transaction_id) AS orders_n, SUM(total_amount) AS spent
    FROM transactions
    GROUP BY visitor_id
)
SELECT u.visitor_id, a.first_event, a.last_event,
       COALESCE(o.orders_n, 0) AS orders_n, COALESCE(o.spent, 0) AS spent
FROM users u
LEFT JOIN activity a ON a.visitorid = u.visitor_id
LEFT JOIN orders o ON o.visitor_id = u.visitor_id;

-- Путь корня состоит из его номера. У ребенка к пути родителя добавляется еще один номер.
CREATE OR REPLACE VIEW vw_category_path AS
WITH RECURSIVE tree AS (
    SELECT categoryid, parentid, CAST(categoryid AS VARCHAR) AS category_path, 1 AS depth
    FROM category_tree
    WHERE parentid IS NULL
    UNION ALL
    SELECT c.categoryid, c.parentid,
           t.category_path || ' > ' || CAST(c.categoryid AS VARCHAR), t.depth + 1
    FROM category_tree c
    JOIN tree t ON c.parentid = t.categoryid
)
SELECT categoryid, parentid, category_path, depth
FROM tree;

-- А.3. Индекс по типу события нужен для отбора просмотров в Б.8 и Б.9.
CREATE INDEX IF NOT EXISTS dz3_event_kind ON events(event);
-- По номеру товара в Б.8 ищем его категорию.
CREATE INDEX IF NOT EXISTS dz3_product_item ON products(item_id);
-- По номеру посетителя в Б.7 и Б.9 ищем страну и устройство.
CREATE INDEX IF NOT EXISTS dz3_user_visitor ON users(visitor_id);
-- При построении дерева для Б.8 по parentid ищем дочерние категории.
CREATE INDEX IF NOT EXISTS dz3_category_parent ON category_tree(parentid);
COMMIT;

-- Б.1. Какая доля посетителей возвращается в следующие месяцы?
WITH activity AS (
    SELECT DISTINCT visitorid, date_trunc('month', timestamp)::DATE AS month_start
    FROM events
), cohorts AS (
    SELECT visitorid, month_start,
           MIN(month_start) OVER (PARTITION BY visitorid) AS cohort
    FROM activity
), counts AS (
    SELECT cohort, date_diff('month', cohort, month_start) AS age, COUNT(*) AS visitors
    FROM cohorts
    GROUP BY cohort, age
), rates AS (
    SELECT c.cohort, c.visitors AS cohort_size, m.age,
           ROUND(100.0 * COALESCE(a.visitors, 0) / NULLIF(c.visitors, 0), 2) AS pct
    FROM counts c
    CROSS JOIN range(6) m(age)
    LEFT JOIN counts a ON a.cohort = c.cohort AND a.age = m.age
    WHERE c.age = 0
      AND c.cohort + m.age * INTERVAL '1 month' <= (SELECT MAX(month_start) FROM activity)
)
SELECT cohort, cohort_size,
       MAX(pct) FILTER (WHERE age = 0) AS m0,
       MAX(pct) FILTER (WHERE age = 1) AS m1,
       MAX(pct) FILTER (WHERE age = 2) AS m2,
       MAX(pct) FILTER (WHERE age = 3) AS m3,
       MAX(pct) FILTER (WHERE age = 4) AS m4,
       MAX(pct) FILTER (WHERE age = 5) AS m5
FROM rates
GROUP BY cohort, cohort_size
ORDER BY cohort;

--cohort    |cohort_size|m0   |m1  |m2|m3|m4|m5|
------------+-----------+-----+----+--+--+--+--+
--2015-05-01|      64240|100.0|7.19|  |  |  |  |
--2015-06-01|     181076|100.0|    |  |  |  |  |

-- Из 64 240 посетителей, впервые замеченных на сайте в мае, в июне вернулись 7,19%.
-- Посетитель мог зайти один раз или возвращаться несколько раз за месяц.
-- В обоих случаях он попадет в эти 7,19% только один раз. Для магазина это доля
-- людей, которых он снова увидел на сайте. Сколько из них при этом что-то купили,
-- по таблице определить нельзя.
-- В июньскую когорту вошли 181 076 человек, почти втрое больше, чем в майскую.
-- Магазин увидел больше новых посетителей, но пока неизвестно, какая часть из них
-- придет снова. Майскую группу мы видим и в месяце первого визита, и месяц спустя.
-- Чтобы так же оценить июньскую, нужны данные о том, сколько ее участников
-- вернулись в июле.

-- Б.2. Как различаются покупатели по давности, числу и сумме заказов?
WITH rfm AS (
    SELECT visitor_id,
           date_diff('day', MAX(timestamp)::DATE, (SELECT MAX(timestamp)::DATE FROM events)) AS recency,
           COUNT(DISTINCT transaction_id) AS frequency, SUM(total_amount) AS monetary
    FROM transactions
    GROUP BY visitor_id
), segments AS (
    SELECT recency, frequency, monetary,
           CASE
               WHEN recency <= 7 AND frequency >= 2
                    AND monetary >= (SELECT quantile_cont(monetary, 0.75) FROM rfm)
                   THEN 'Champions'
               WHEN recency <= 14 AND frequency >= 2 THEN 'Loyal'
               WHEN recency <= 7 AND frequency = 1 THEN 'New'
               WHEN recency <= 14 THEN 'At Risk'
               ELSE 'Lost'
           END AS segment
    FROM rfm
)
SELECT segment, COUNT(*) AS buyers, ROUND(AVG(recency), 1) AS avg_days,
       ROUND(AVG(frequency), 2) AS avg_orders, ROUND(SUM(monetary), 2) AS revenue
FROM segments
GROUP BY segment
ORDER BY buyers DESC, segment;

--segment  |buyers|avg_days|avg_orders|revenue   |
-----------+------+--------+----------+----------+
--Lost     |   824|    18.9|      1.21|1184203.01|
--New      |   583|     3.1|       1.0| 698689.68|
--At Risk  |   536|    10.9|       1.0| 635330.94|
--Loyal    |    73|     9.1|      5.77| 454187.35|
--Champions|    62|     3.0|      8.27| 613541.84|

-- Больше всего выручки за период принесли покупатели из группы Lost. На 824 человека
-- пришлось 1 184 203,01, хотя с последней покупки у них прошло в среднем 18,9 дня.
-- Поэтому списывать всю группу со счетов рано. В ней много людей, которые уже
-- покупали в магазине, а вернутся ли они, по этой таблице судить нельзя.
-- У New и Champions с последней покупки прошло примерно по три дня, но история
-- заказов у них разная. В New входят 583 покупателя со средним в один заказ,
-- а в Champions всего 62 человека, зато в среднем по 8,27 заказа. При такой
-- разнице в численности выручка групп оказалась близкой: 698 689,68 у New
-- и 613 541,84 у Champions. Для магазина здесь два разных вопроса. Что побудит
-- нового клиента сделать второй заказ? И за какими товарами уже возвращаются
-- постоянные покупатели?

-- Б.3. Сколько выручки накопилось в расчете на одного посетителя когорты?
WITH members AS (
    SELECT visitor_id, date_trunc('month', first_event)::DATE AS cohort
    FROM vw_user_lifetime
    WHERE first_event IS NOT NULL
), sizes AS (
    SELECT cohort, COUNT(*) AS visitors
    FROM members
    GROUP BY cohort
), months AS (
    SELECT month_start
    FROM generate_series(
        (SELECT MIN(cohort) FROM sizes),
        (SELECT date_trunc('month', MAX(timestamp)) FROM events),
        INTERVAL '1 month'
    ) AS calendar(month_start)
), sales AS (
    SELECT m.cohort, date_trunc('month', t.timestamp) AS month_start, SUM(t.total_amount) AS revenue
    FROM transactions t
    JOIN members m ON m.visitor_id = t.visitor_id
    GROUP BY m.cohort, month_start
), totals AS (
    SELECT s.cohort, date_diff('month', s.cohort, m.month_start) AS age, s.visitors,
           COALESCE(p.revenue, 0) AS revenue,
           SUM(COALESCE(p.revenue, 0)) OVER (
               PARTITION BY s.cohort ORDER BY m.month_start
           ) AS cumulative
    FROM sizes s
    JOIN months m ON m.month_start >= s.cohort
    LEFT JOIN sales p ON p.cohort = s.cohort AND p.month_start = m.month_start
)
SELECT cohort, age, visitors, ROUND(revenue, 2) AS revenue, ROUND(cumulative, 2) AS cumulative,
       ROUND(cumulative / NULLIF(visitors, 0), 2) AS ltv
FROM totals
ORDER BY cohort, age;

--cohort    |age|visitors|revenue   |cumulative|ltv  |
------------+---+--------+----------+----------+-----+
--2015-05-01|  0|   64240| 880271.84| 880271.84| 13.7|
--2015-05-01|  1|   64240| 435221.31|1315493.15|20.48|
--2015-06-01|  0|  181076|2270459.67|2270459.67|12.54|

-- В июне посетители майской когорты принесли магазину еще 435 221,31 сверх тех
-- 880 271,84, которые пришлись на май. В расчете на одного посетителя накопленная
-- выручка выросла с 13,70 до 20,48. В обоих случаях сумму делили на одни и те же
-- 64 240 человек, включая тех, кто ничего не купил. Если оценивать майскую аудиторию
-- только по покупкам в месяц первого визита, часть ее выручки останется за рамками расчета.
-- Июньская когорта уже в первый месяц принесла 2 270 459,67. При этом на одного
-- посетителя пришлось 12,54 против 13,70 у майской группы за ее первый месяц.
-- Большая общая сумма здесь объясняется численностью июньской когорты: в нее вошли
-- 181 076 человек. Сравнить, сколько обе группы принесли за два месяца, пока нельзя:
-- для майской в таблице есть покупки следующего месяца, для июньской таких данных еще нет.

-- Б.4. Как меняются дневная выручка и ее средние за 7 и 30 дней?
WITH days AS (
    SELECT d::DATE AS day
    FROM generate_series(
        (SELECT MIN(timestamp)::DATE FROM events),
        (SELECT MAX(timestamp)::DATE FROM events),
        INTERVAL '1 day'
    ) AS calendar(d)
), sales AS (
    SELECT timestamp::DATE AS day, SUM(total_amount) AS revenue
    FROM transactions
    GROUP BY day
), daily AS (
    SELECT d.day, COALESCE(s.revenue, 0) AS revenue
    FROM days d
    LEFT JOIN sales s ON s.day = d.day
)
SELECT day, ROUND(revenue, 2) AS revenue,
       ROUND(AVG(revenue) OVER (ORDER BY day ROWS BETWEEN 6 PRECEDING AND CURRENT ROW), 2) AS ma_7d,
       ROUND(AVG(revenue) OVER (ORDER BY day ROWS BETWEEN 29 PRECEDING AND CURRENT ROW), 2) AS ma_30d
FROM daily
ORDER BY day;

--day       |revenue  |ma_7d    |ma_30d   |
------------+---------+---------+---------+
--2015-05-26|150331.02|150331.02|150331.02|
--2015-05-27|190395.33|170363.18|170363.18|
--2015-05-28|213154.48|184626.94|184626.94|
--2015-05-29|120062.18|168485.75|168485.75|
--2015-05-30|104188.32|155626.27|155626.27|
--2015-05-31|102140.51|146711.97|146711.97|

-- С 26 по 28 мая дневная выручка выросла со 150 331,02 до 213 154,48. Если бы
-- магазин взял 28 мая за ориентир для прогноза, он бы завысил ожидания на каждый
-- из трех следующих дней. Уже 29 мая выручка упала до 120 062,18, а затем снижалась
-- еще два дня подряд. По этим суммам нельзя определить, стало ли меньше заказов
-- или покупатели стали тратить меньше за один заказ.
-- К 31 мая средняя выручка за день составила 146 711,97, хотя в сам этот день
-- магазин получил 102 140,51. В среднем все еще учитываются высокие суммы 27 и 28 мая.
-- Оба столбца со средними пока совпадают. С начала наблюдения прошло всего шесть
-- дней, поэтому и в недельный, и в тридцатидневный расчет вошли одни и те же даты.

-- Б.5. Насколько изменилась выручка между доступными частями мая и июня?
WITH days AS (
    SELECT d::DATE AS day
    FROM generate_series(
        (SELECT MIN(timestamp)::DATE FROM events),
        (SELECT MAX(timestamp)::DATE FROM events),
        INTERVAL '1 day'
    ) AS calendar(d)
), sales AS (
    SELECT timestamp::DATE AS day, SUM(total_amount) AS revenue
    FROM transactions
    GROUP BY day
), months AS (
    SELECT date_trunc('month', d.day)::DATE AS month_start, COUNT(*) AS days_observed,
           SUM(COALESCE(s.revenue, 0)) AS revenue
    FROM days d
    LEFT JOIN sales s ON s.day = d.day
    GROUP BY month_start
), comparison AS (
    SELECT month_start, days_observed, revenue,
           LAG(revenue) OVER (ORDER BY month_start) AS previous
    FROM months
)
SELECT month_start, days_observed, ROUND(revenue, 2) AS revenue, ROUND(previous, 2) AS previous,
       ROUND(100.0 * (revenue - previous) / NULLIF(previous, 0), 2) AS mom_pct,
       ROUND(revenue / NULLIF(days_observed, 0), 2) AS revenue_per_day
FROM comparison
ORDER BY month_start;

--month_start|days_observed|revenue   |previous |mom_pct|revenue_per_day|
-------------+-------------+----------+---------+-------+---------------+
-- 2015-05-01|            6| 880271.84|         |       |      146711.97|
-- 2015-06-01|           18|2705680.98|880271.84| 207.37|      150315.61|

-- За шесть дней мая магазин получил 880 271,84, а за восемнадцать дней июня
-- выручка составила 2 705 680,98. Отсюда и рост на 207,37%. Если смотреть
-- только на этот процент, можно решить, что в июне магазин за день стал продавать
-- втрое больше. Но сами периоды различаются по длине ровно в три раза.
-- В пересчете на день разница гораздо скромнее. В мае магазин получал в среднем
-- 146 711,97 за день, в июне получалось 150 315,61. Июнь по этому показателю
-- немного опережает май, хотя судить по шести майским дням о продажах за весь
-- месяц рано. Для прогноза дневной выручки эти два средних дают более реалистичный
-- ориентир, чем прибавка в 207,37%. В майской строке процент пуст, поскольку
-- предыдущего месяца для сравнения в таблице нет.

-- Б.6. Есть ли операции дальше двух стандартных отклонений от средней суммы?
WITH stats AS (
    SELECT AVG(total_amount) AS mean_amount, STDDEV_SAMP(total_amount) AS sd
    FROM transactions
)
SELECT ROUND(s.mean_amount - 2 * s.sd, 2) AS lower_bound,
       ROUND(s.mean_amount + 2 * s.sd, 2) AS upper_bound,
       COUNT(t.total_amount) OVER () AS outlier_count,
       t.transaction_id, t.timestamp, t.total_amount,
       ROUND((t.total_amount - s.mean_amount) / NULLIF(s.sd, 0), 2) AS z_score
FROM stats s
LEFT JOIN transactions t ON ABS(t.total_amount - s.mean_amount) > 2 * s.sd
ORDER BY t.total_amount DESC, t.transaction_id;

--lower_bound|upper_bound|outlier_count|transaction_id|timestamp|total_amount|z_score|
-------------+-----------+-------------+--------------+---------+------------+-------+
--    -100.02|    2177.02|            0|              |         |            |       |

-- Ни одна сумма покупки не вышла за границы от минус 100,02 до 2 177,02.
-- В таблице поэтому осталась одна строка с самими границами и числом выбросов,
-- равным нулю. Номер операции, время и сумма пусты, поскольку ни одна конкретная
-- покупка в выборку не попала. По той же причине пуст и z_score. 
-- Для магазина здесь важна нижняя граница. Она оказалась ниже нуля, поэтому даже
-- покупка на совсем небольшую положительную сумму пройдет такую проверку. С другой
-- стороны, верхняя граница общая для всех покупателей. Сумма, привычная для одного
-- человека, может быть необычно высокой для другого. Если магазин хочет все-таки находить
-- именно такие случаи, ему стоит сравнивать очередную покупку клиента с его
-- собственными предыдущими заказами.

-- Б.7. Сколько просмотров, добавлений в корзину и событий покупки было в каждой стране?
SELECT u.country,
       COUNT(*) FILTER (WHERE e.event = 'view') AS n_views,
       COUNT(*) FILTER (WHERE e.event = 'addtocart') AS n_addtocarts,
       COUNT(*) FILTER (WHERE e.event = 'transaction') AS n_purchase_events
FROM events e
LEFT JOIN users u ON u.visitor_id = e.visitorid
GROUP BY u.country
ORDER BY n_views DESC, u.country;


--country   |n_views|n_addtocarts|n_purchase_events|
------------+-------+------------+-----------------+
--Russia    | 184322|        4989|             1777|
--Kazakhstan|  46214|        1062|              370|
--Kirgizia  |  45726|        1153|              403|
--USA       |  44247|        1093|              295|
--China     |  44056|        1094|              320|
--Belarus   |  43659|        1062|              353|

-- Среди представленных стран Россия занимает первое место по всем трем показателям.
-- На нее приходится 184 322 просмотра, 4 989 добавлений в корзину и 1 777 событий
-- покупки. Для сравнения поведения посетителей интереснее взять страны с близким
-- числом просмотров. В Казахстане товары смотрели чуть чаще, чем в Киргизии
-- (46 214 против 45 726), а добавлений в корзину и событий покупки больше в Киргизии.
-- У США и Китая число добавлений в корзину различается всего на одно: 1 093 и 1 094.
-- При этом в Китае зарегистрировано 320 событий покупки, а в США 295. По этим
-- числам еще нельзя сказать, что покупатель в Китае чаще завершает заказ. Один
-- человек мог несколько раз открыть товар или добавить его в корзину. Чтобы сравнить
-- долю покупателей по странам, магазину нужно посчитать, сколько разных посетителей
-- зашли на сайт и сколько из них совершили покупку.

-- Б.8. На какие ветки каталога приходится больше всего просмотров?
WITH direct_views AS (
    SELECT p.category_id, GROUPING(p.category_id) AS is_total, COUNT(*) AS views_n
    FROM events e
    LEFT JOIN products p ON p.item_id = e.itemid
    WHERE e.event = 'view'
    GROUP BY ROLLUP(p.category_id)
)
SELECT CASE WHEN d.is_total = 1 THEN 'Всего'
            ELSE COALESCE(parent.category_path, 'Без пути') END AS category_path,
       CASE WHEN d.is_total = 1 THEN 0 ELSE COALESCE(parent.depth, 1) END AS depth,
       SUM(d.views_n) AS views_n
FROM direct_views d
LEFT JOIN vw_category_path child ON child.categoryid = d.category_id
LEFT JOIN vw_category_path parent
    ON child.category_path = parent.category_path
    OR starts_with(child.category_path, parent.category_path || ' > ')
GROUP BY 1, 2
ORDER BY depth, views_n DESC, category_path;

--category_path|depth|views_n|
---------------+-----+-------+
--Всего        |    0| 451667|
--140          |    1| 103422|
--1600         |    1|  61474|
--1532         |    1|  42362|
--653          |    1|  39188|
--1482         |    1|  38097|

-- Из 451 667 просмотров товаров 103 422 пришлись на ветку 140. Это почти столько же,
-- сколько у двух следующих веток вместе: у 1600 было 61 474 просмотра, у 1532
-- еще 42 362. Строка «Всего» уже включает эти просмотры. Все пять категорий
-- в таблице находятся на первом уровне, поэтому по ним видно, как внимание
-- посетителей распределилось между крупными разделами каталога.
-- Если магазин хочет понять, какие товары чаще привлекают внимание, начать стоит
-- с ветки 140. Пока неясно, за счет чего она вышла вперед: возможно, посетители
-- смотрели много разных товаров, а возможно, основную часть просмотров собрали
-- несколько карточек. Для решения о закупках это существенная разница. Возможно, стоит
-- посмотреть, как просмотры распределились внутри ветки и какие из этих товаров
-- в итоге покупали.

-- Б.9. План запроса Б.7.
EXPLAIN ANALYZE
SELECT u.country,
       COUNT(*) FILTER (WHERE e.event = 'view') AS n_views,
       COUNT(*) FILTER (WHERE e.event = 'addtocart') AS n_addtocarts,
       COUNT(*) FILTER (WHERE e.event = 'transaction') AS n_purchase_events
FROM events e
LEFT JOIN users u ON u.visitor_id = e.visitorid
GROUP BY u.country
ORDER BY n_views DESC, u.country;

-- Сколько минут проходит от первого просмотра до первой покупки на разных устройствах?
WITH first_views AS (
    SELECT visitorid, MIN(timestamp) AS first_view
    FROM events
    WHERE event = 'view'
    GROUP BY visitorid
), first_orders AS (
    SELECT v.visitorid, v.first_view, MIN(t.timestamp) AS first_order
    FROM first_views v
    JOIN transactions t ON t.visitor_id = v.visitorid
    GROUP BY v.visitorid, v.first_view
), elapsed AS (
    SELECT u.device_type, epoch(o.first_order - o.first_view) / NULLIF(60.0, 0) AS minutes
    FROM first_orders o
    JOIN users u ON u.visitor_id = o.visitorid
    WHERE o.first_order >= o.first_view
)
SELECT device_type, COUNT(*) AS buyers, ROUND(MEDIAN(minutes), 1) AS median_minutes,
       ROUND(quantile_cont(minutes, 0.90), 1) AS p90_minutes
FROM elapsed
GROUP BY device_type
ORDER BY buyers DESC, device_type;


--device_type|buyers|median_minutes|p90_minutes|
-------------+------+--------------+-----------+
--mobile     |  1009|          18.1|     3300.1|
--desktop    |   782|          20.2|     3003.6|
--tablet     |   204|          18.8|     3392.3|

-- У половины покупателей из группы mobile между первым просмотром и первой покупкой
-- прошло не больше 18,1 минуты. Для tablet медиана составила 18,8 минуты, для desktop
-- она чуть выше, 20,2 минуты. Но если посмотреть, сколько времени понадобилось 90%
-- покупателей, порядок меняется. Наименьшее значение уже у desktop: 3 003,6 минуты
-- против 3 300,1 у mobile и 3 392,3 у tablet. 
-- Для магазина здесь важен разброс по времени. Хотя половина покупателей в каждой
-- группе уложилась примерно в двадцать минут, часть людей оформила первую покупку
-- больше чем через двое суток после просмотра. Поэтому отправлять напоминание всем
-- через двадцать минут только на основании медианы было бы поспешно. В таблицу вошли люди, которые в итоге купили. 
-- Какой срок напоминания поможет тем, кто пока ничего не заказал, по этим данным определить нельзя.

-- В. Экспорт месячных когорт
COPY (
    WITH activity AS (
        SELECT DISTINCT visitorid, date_trunc('month', timestamp)::DATE AS month_start
        FROM events
    ), cohorts AS (
        SELECT visitorid, month_start,
               MIN(month_start) OVER (PARTITION BY visitorid) AS cohort
        FROM activity
    ), counts AS (
        SELECT cohort, date_diff('month', cohort, month_start) AS age, COUNT(*) AS visitors
        FROM cohorts
        GROUP BY cohort, age
    ), rates AS (
        SELECT c.cohort, c.visitors AS cohort_size, m.age,
               ROUND(100.0 * COALESCE(a.visitors, 0) / NULLIF(c.visitors, 0), 2) AS pct
        FROM counts c
        CROSS JOIN range(6) m(age)
        LEFT JOIN counts a ON a.cohort = c.cohort AND a.age = m.age
        WHERE c.age = 0
          AND c.cohort + m.age * INTERVAL '1 month' <= (SELECT MAX(month_start) FROM activity)
    )
    SELECT cohort, cohort_size,
           MAX(pct) FILTER (WHERE age = 0) AS m0,
           MAX(pct) FILTER (WHERE age = 1) AS m1,
           MAX(pct) FILTER (WHERE age = 2) AS m2,
           MAX(pct) FILTER (WHERE age = 3) AS m3,
           MAX(pct) FILTER (WHERE age = 4) AS m4,
           MAX(pct) FILTER (WHERE age = 5) AS m5
    FROM rates
    GROUP BY cohort, cohort_size
    ORDER BY cohort
) TO 'cohort.parquet' (FORMAT PARQUET);
