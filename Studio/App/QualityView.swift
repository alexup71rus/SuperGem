import SwiftUI

struct QualityView: View {
    @Environment(StudioState.self) private var state
    @State private var showDetails = false
    let version: AdapterVersion

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Проверка на отложенных диалогах").heading()
                Spacer()
                if let count = version.validationCount, count > 0 {
                    Text(exampleCount(count)).chip(.brand)
                }
            }
            if state.run.phase == .evaluating && state.run.completion == version.id {
                HStack {
                    Text(state.run.status).muted()
                    Spacer()
                    Text(state.run.progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                }
                ProgressView(value: state.run.progress).accessibilityLabel("Ход проверки")
                StopButton(title: "Остановить проверку")
            } else if let report = version.quality {
                metrics(report)
            } else if let issue = version.qualityIssue {
                Label(issue, systemImage: "exclamationmark.triangle").muted().textSelection(.enabled)
            } else {
                Text(emptyMessage).muted()
            }
        }.frame(maxWidth: .infinity, alignment: .leading).panel(14)
    }

    private var emptyMessage: String {
        switch version.validationCount {
        case nil: "У этой версии нет сохранённого отчёта."
        case 0: "Для этой версии не откладывались диалоги."
        default: "Отчёт проверки не сохранён."
        }
    }

    private func metrics(_ report: QualityReport) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
                headings
                if report.toolScenarios > 0 {
                    row("Сценарии с точными вызовами", report, \.exactToolScenarios, total: report.toolScenarios)
                        .help("В каждом ответе сценария должны совпасть все ожидаемые вызовы, включая аргументы, и решения ответить без вызова.")
                }
                if report.toolTurns > 0 {
                    row("Ответы с точными вызовами", report, \.exactToolTurns, total: report.toolTurns)
                        .help("В ответах, где ожидались вызовы, совпали их имена и типизированные аргументы.")
                }
                if report.noCallTurns > 0 {
                    row("Лишние вызовы", report, \.falseCallTurns, total: report.noCallTurns)
                        .help("Ответы с вызовом там, где ожидался ответ без вызова. Меньше — лучше.")
                }
                if report.textTurns > 0 {
                    GridRow {
                        Text("Совпадение слов в ответах")
                        value(overlap(report.before.textSimilarity))
                        value(overlap(report.after.textSimilarity), adapted: true)
                    }.font(.callout).help("Среднее совпадение слов с финальными ответами из набора. Смысл ответа нужно проверить вручную.")
                }
                if let count = report.toolResultTextTurns, count > 0 {
                    GridRow {
                        Text("Совпадение слов после функций")
                        value(overlap(report.before.toolResultTextSimilarity))
                        value(overlap(report.after.toolResultTextSimilarity), adapted: true)
                    }.font(.callout)
                        .help("Совпадение слов с образцами ответов сразу после результатов функций (\(count)). Ошибочный, пропущенный или лишний вызов даёт 0. Точность фактов проверяется вручную.")
                }
            }
            DisclosureGroup("Подробности проверки", isExpanded: $showDetails) {
                VStack(alignment: .leading, spacing: 10) {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
                        headings
                        row("Корректный формат ответа", report, \.validTurns, total: report.assistantTurns)
                        row("Некорректный формат ответа", report, \.invalidTurns, total: report.assistantTurns)
                        if report.toolTurns > 0 {
                            row("Совпали имена функций", report, \.exactToolNameTurns, total: report.toolTurns)
                        }
                    }
                    if let pairs = report.decisions {
                        if report.toolTurns > 0 {
                            Text("Выбор функций улучшился на \(pairs.gained) шагах и ухудшился на \(pairs.lost).")
                        }
                        if report.noCallTurns > 0 {
                            Text("Лишние вызовы исчезли на \(pairs.avoided) шагах и появились на \(pairs.introduced).")
                        }
                        if pairs.followUps.count > 0 || pairs.menuChanges.count > 0 {
                            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
                                headings
                                subset("После первого запроса", pairs.followUps)
                                subset("После смены набора функций", pairs.menuChanges)
                            }
                        }
                        Text("Здесь учитывается выбор нужных функций или ответ без вызова. Формат должен быть корректным. Значения аргументов проверяются отдельно.").muted()
                    }
                    if report.textTurns > 0 {
                        Text("Совпадение слов усреднено по финальным ответам без вызовов (\(report.textTurns)). Метрика сравнивает слова, а смысл оценивается при чтении ответов.").muted()
                    }
                    Text("Для каждого шага обе модели получают историю из примера до этого ответа. Результаты функций берутся из диалога. Сами функции не запускаются.").muted()
                }.padding(.top, 9)
            }
        }
    }

    @ViewBuilder private func subset(_ title: String, _ group: DecisionComparison.Subset) -> some View {
        if group.count > 0 {
            GridRow {
                Text(title)
                value("\(group.before) из \(group.count)")
                value("\(group.after) из \(group.count)", adapted: true)
            }.font(.callout)
        }
    }

    private var headings: some View {
        GridRow {
            Text("Показатель").font(.caption).foregroundStyle(.secondary)
            value("Базовая").font(.caption)
            value("С LoRA", adapted: true).font(.caption)
        }.accessibilityAddTraits(.isHeader)
    }

    private func row(_ title: String, _ report: QualityReport, _ key: KeyPath<QualityMetrics, Int>, total: Int) -> some View {
        GridRow {
            Text(title)
            value("\(report.before[keyPath: key]) из \(total)")
            value("\(report.after[keyPath: key]) из \(total)", adapted: true)
        }.font(.callout)
    }

    private func value(_ text: String, adapted: Bool = false) -> some View {
        Text(text).fontWeight(adapted ? .semibold : .regular).monospacedDigit()
            .foregroundStyle(adapted ? Color.brand : Color.secondary)
            .fixedSize().frame(minWidth: 65, alignment: .trailing)
            .gridColumnAlignment(.trailing)
    }

    private func overlap(_ similarity: Double?) -> String {
        similarity?.formatted(.percent.precision(.fractionLength(0))) ?? "—"
    }
}
