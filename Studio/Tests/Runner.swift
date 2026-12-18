import Foundation

@main enum StudioTests {
    static func main() async throws {
        setlinebuf(stdout)
        let flags = CommandLine.arguments
        if flags.count == 2, flags[1] == StudioWorker.flag { exit(await StudioWorker.run()) }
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
        try TextImportTests.run()
        try QualityTests.run()
        try TrainingMixTests.run()
        try TrainingSetupTests.run()
        try AttemptTests.run()
        try await PhoneTransferTests.run()
        try PhoneChatTests.run()
        try await DownloadTests.run()
        try LibraryTests.run()
        try OptimizerTests.run()
        try GGUFTests.run()
        print("Studio tests passed")
    }
}
