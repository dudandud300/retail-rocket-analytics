library(nanoparquet)
library(pheatmap)

cohorts <- read_parquet("cohort.parquet")
retention <- as.matrix(cohorts[paste0("m", 0:5)])
rownames(retention) <- format(cohorts$cohort, "%m.%Y")

labels <- matrix("", nrow = nrow(retention), ncol = ncol(retention))
observed <- !is.na(retention)
labels[observed] <- paste0(format(retention[observed], trim = TRUE,
                                  decimal.mark = ",", drop0trailing = TRUE), "%")

pheatmap(
  retention,
  cluster_rows = FALSE,
  cluster_cols = FALSE,
  color = colorRampPalette(c("#e2f2ef", "#64b7a9"))(100),
  breaks = 0:100,
  legend_breaks = c(0, 50, 100),
  legend_labels = c("0%", "50%", "100%"),
  na_col = "#e6e8e9",
  display_numbers = labels,
  number_color = "black",
  angle_col = "0",
  main = "Удержание по месяцу первого визита",
  filename = "Rplot.png",
  width = 8, height = 3
)

# В июне на сайт вернулись 7,19% посетителей из майской когорты.
# В эту долю входит и тот, кто зашел всего один раз посмотреть товар и тот, кто возвращался несколько раз за месяц.
# Серые ячейки легко принять за нулевое удержание, хотя цвет здесь означает, что за этот месяц нет наблюдений.
# Например, для июньской когорты m1 приходится на июль: пока июльских данных нет, сравнить ее с майской по доле вернувшихся нельзя.
