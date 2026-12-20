import Foundation

@main enum StudioTests {
    static func main() async throws {
        setlinebuf(stdout)
        let flags = CommandLine.arguments
        if flags.count == 2, flags[1] == StudioWorker.flag { exit(await StudioWorker.run()) }
        if flags.count == 3, flags[1] == "audit-metal" {
            do { try MetalTrainingTests.run(URL(fileURLWithPath: flags[2])) }
            catch { print(error); exit(1) }
            return
        }
        if flags.count >= 3, flags[1] == "audit-decoder" {
            do {
                for path in flags.dropFirst(2) { try DecoderTests.run(URL(fileURLWithPath: path)) }
            } catch { print(error); exit(1) }
            return
        }
        if flags.count >= 3, flags[1] == "audit-cache" {
            do {
                for path in flags.dropFirst(2) { try await CacheTests.run(URL(fileURLWithPath: path)) }
            } catch { print(error); exit(1) }
            return
        }
        if [3, 4].contains(flags.count), flags[1] == "audit-snapshot" {
            do {
                try PhoneChatTests.auditSnapshot(URL(fileURLWithPath: flags[2]),
                                                 model: flags.count == 4 ? URL(fileURLWithPath: flags[3]) : nil)
            } catch { print(error); exit(1) }
            return
        }
        if flags.count >= 2, flags[1] == "audit" {
            do {
                try checkExamples()
                try OptimizerTests.runNumericalChecks()
                try CausalAttentionTests.run()
                try DeltaNetTests.run()
                try GGUFTests.run()
                print("PASS Studio audit (no training)")
                for path in flags.dropFirst(2) { try FeatureTests.run(URL(fileURLWithPath: path)) }
            } catch { print(error); exit(1) }
            return
        }
        if flags.count == 3, flags[1] == "phone" {
            do { try await PhoneChatTests.connected(bundle: flags[2]) }
            catch { print(error.localizedDescription); exit(1) }
            return
        }
        if flags.count == 2, flags[1] == "catalog" {
            try await DownloadTests.liveCatalog()
            return
        }
        if flags.count >= 3, flags[1] == "inspect" {
            for path in flags.dropFirst(2) {
                let model = try ModelReference(URL(fileURLWithPath: path))
                print(model.label, model.architecture, "train", model.canTrain)
            }
            return
        }
        if flags.count == 3, ["template", "manual"].contains(flags[1]) {
            let file = URL(fileURLWithPath: flags[2])
            let tools = StudioToolCatalog.groups.flatMap(\.tools)
            let template = try flags[1] == "manual" ? ManualTemplate(tools: tools).document() : ExportTemplate(tools: tools).document()
            try Data(template.utf8).write(to: file, options: .withoutOverwriting)
            return
        }
        if [3, 4].contains(flags.count), flags[1] == "pipeline" {
            do {
                try await PipelineTests.run(URL(fileURLWithPath: flags[2]),
                                            export: flags.count == 4 ? URL(fileURLWithPath: flags[3]) : nil)
            } catch { print(error); exit(1) }
            return
        }
        if flags.count >= 3, flags[1] == "train" {
            for path in flags.dropFirst(2) {
                do { try await FeatureTests.roundTrip(URL(fileURLWithPath: path)) }
                catch { print(error); exit(1) }
            }
            return
        }
        if flags.count >= 3, flags[1] == "features" {
            for path in flags.dropFirst(2) {
                do { try FeatureTests.run(URL(fileURLWithPath: path)) }
                catch { print(error); exit(1) }
            }
            return
        }
        if flags.count >= 3, flags[1] == "replay" {
            for path in flags.dropFirst(2) {
                do { try ReplayTests.run(URL(fileURLWithPath: path)) }
                catch { print(error); exit(1) }
            }
            return
        }
        try checkExamples()
        try await PhoneTransferTests.run()
        try await DownloadTests.run()
        try OptimizerTests.run()
        try GGUFTests.run()
        print("Studio tests passed")
    }

    @MainActor private static func checkExamples() throws {
        try TextImportTests.run()
        try QualityTests.run()
        try TrainingMixTests.run()
        try TrainingControlTests.run()
        try TrainingSetupTests.run()
        try AttemptTests.run()
        try PhoneChatTests.run()
        try LibraryTests.run()
        try PipelineTests.checkCompletionFormats()
    }
}
