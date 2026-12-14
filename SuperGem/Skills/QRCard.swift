import AVFoundation
import CoreImage.CIFilterBuiltins
import PhotosUI
import SwiftUI
import Vision

enum QRCodec {
    private static let context = CIContext()

    static func wifi(name: String, password: String, open: Bool) -> String {
        func escaped(_ value: String) -> String {
            value.map { "\\;,:\"".contains($0) ? "\\" + String($0) : String($0) }.joined()
        }
        let credentials = open ? "" : "P:" + escaped(password) + ";"
        return "WIFI:T:" + (open ? "nopass" : "WPA") + ";S:" + escaped(name) + ";" + credentials + "H:false;;"
    }

    static func contact(name: String, phone: String, email: String) -> String {
        func field(_ value: String) -> String {
            value.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: ";", with: "\\;")
                .replacingOccurrences(of: ",", with: "\\,")
                .components(separatedBy: .newlines).joined(separator: "\\n")
        }
        var lines = ["BEGIN:VCARD", "VERSION:3.0", "N:" + field(name) + ";;;;", "FN:" + field(name)]
        if !phone.isEmpty { lines.append("TEL;TYPE=CELL:" + field(phone)) }
        if !email.isEmpty { lines.append("EMAIL:" + field(email)) }
        lines.append("END:VCARD")
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    static func image(_ text: String) -> UIImage? {
        guard !text.isEmpty, text.utf8.count <= 2000 else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let padded = output.extent.insetBy(dx: -4, dy: -4)
        let white = CIImage(color: .white).cropped(to: padded)
        let code = output.composited(over: white).transformed(by: CGAffineTransform(scaleX: 9, y: 9))
        guard let image = context.createCGImage(code, from: code.extent) else { return nil }
        return UIImage(cgImage: image)
    }

    static func read(_ photo: Data) throws -> [String] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        if (try? VNImageRequestHandler(data: photo).perform([request])) != nil,
           let results = request.results?.compactMap(\.payloadStringValue), !results.isEmpty {
            return results
        }
        // Vision can fail to create an inference context on some devices.
        if let source = CIImage(data: photo, options: [.applyOrientationProperty: true]),
           let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: context,
                                     options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]) {
            let results = detector.features(in: source).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
            if !results.isEmpty { return results }
        }
        throw SuperGemError("QR-код не найден. Попробуйте другое фото.")
    }
}

struct QRCard: View {
    private let photo: Data?
    @State private var mode: QRSeed.Kind
    @State private var fields: [QRSeed.Kind: String]
    @State private var password = ""
    @State private var open = false
    @State private var phone = ""
    @State private var email = ""
    @State private var image: UIImage?
    @State private var picked: PhotosPickerItem?
    @State private var camera = false
    @State private var capture: Data?
    @State private var results: [String] = []
    @State private var error: String?
    @State private var reading = false
    @Environment(\.colorScheme) private var scheme

    init(seed: QRSeed, photo: Data?) {
        self.photo = photo
        _mode = State(initialValue: seed.kind)
        _fields = State(initialValue: [seed.kind: seed.value])
    }

    private var payload: String {
        let input = fields[mode] ?? ""
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "" }
        switch mode {
        case .wifi:
            return open || !password.isEmpty ? QRCodec.wifi(name: input, password: password, open: open) : ""
        case .contact: return QRCodec.contact(name: value, phone: phone, email: email)
        case .text: return input
        case .url:
            let url = value.contains("://") ? value : "https://" + value
            guard let components = URLComponents(string: url),
                  ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
                  let host = components.host, !host.isEmpty else { return "" }
            return url
        case .scan: return ""
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Label("QR-код", systemImage: "qrcode").font(.headline)
                Spacer()
                Button { mode = mode == .scan ? .url : .scan } label: {
                    Label(mode == .scan ? "Создать" : "Распознать",
                          systemImage: mode == .scan ? "plus" : "viewfinder")
                        .font(.subheadline.weight(.medium))
                }
            }
            if mode != .scan {
                Picker("Содержимое", selection: $mode) {
                    Text("Ссылка").tag(QRSeed.Kind.url)
                    Text("Текст").tag(QRSeed.Kind.text)
                    Text("Wi-Fi").tag(QRSeed.Kind.wifi)
                    Text("Контакт").tag(QRSeed.Kind.contact)
                }.pickerStyle(.segmented)
            }
            if mode == .scan { scanner } else { creator }
        }
        .padding(16).frame(maxWidth: .infinity)
        .background(LinearGradient(colors: [Color.indigo.opacity(scheme == .dark ? 0.26 : 0.12), .teal.opacity(0.10)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .buttonStyle(.borderless)
        .textFieldStyle(.roundedBorder)
        .task(id: payload) {
            let text = payload
            image = nil
            guard !text.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled else { return }
            let generated = await Task.detached(priority: .userInitiated) { QRCodec.image(text) }.value
            if !Task.isCancelled { image = generated }
        }
        .fullScreenCover(isPresented: $camera) {
            CaptureQR { data in camera = false; if let data { capture = data } }.ignoresSafeArea()
        }
        .task(id: picked) {
            guard let picked else { return }
            await recognize { try await picked.loadTransferable(type: Data.self) }
            self.picked = nil
        }
        .onChange(of: capture) { _, value in
            guard let value else { return }
            capture = nil
            Task { await recognize { value } }
        }
        .task {
            if mode == .scan, let photo { await recognize { photo } }
        }
    }

    private func field(_ kind: QRSeed.Kind) -> Binding<String> {
        Binding(get: { fields[kind] ?? "" }, set: { fields[kind] = $0 })
    }

    private var creator: some View {
        VStack(spacing: 10) {
            Group {
                switch mode {
                case .url:
                    TextField("Адрес сайта", text: field(.url)).keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                case .text:
                    TextField("Введите текст", text: field(.text), axis: .vertical)
                        .lineLimit(1...4)
                case .wifi:
                    TextField("Название сети", text: field(.wifi)).textInputAutocapitalization(.never)
                    HStack {
                        if !open { SecureField("Пароль", text: $password) }
                        Toggle("Без пароля", isOn: $open).font(.caption).fixedSize()
                    }
                case .contact:
                    TextField("Имя", text: field(.contact))
                    HStack {
                        TextField("Телефон", text: $phone).keyboardType(.phonePad)
                        TextField("Почта", text: $email).keyboardType(.emailAddress).textInputAutocapitalization(.never)
                    }
                case .scan: EmptyView()
                }
            }
            .autocorrectionDisabled()
            if payload.utf8.count > 2000 {
                Text("Слишком много данных для QR-кода. Сократите текст.").font(.footnote)
            } else if let image {
                let code = Image(uiImage: image)
                code.interpolation(.none).resizable().scaledToFit().frame(width: 166, height: 166)
                    .clipShape(.rect(cornerRadius: 10)).accessibilityLabel("Готовый QR-код")
                ShareLink(item: code, preview: SharePreview("QR-код", image: code)) {
                    Label("Поделиться", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent)
            } else {
                Image(systemName: "qrcode").font(.system(size: 78)).foregroundStyle(.secondary.opacity(0.45)).padding(.top, 18)
                Text("Заполните поля, и здесь появится код").font(.subheadline).foregroundStyle(.secondary)
            }
            Text("Данные из полей остаются на iPhone.").font(.caption).foregroundStyle(.secondary)
        }.padding(.horizontal, 1)
    }

    private var scanner: some View {
        VStack(spacing: 12) {
            if results.isEmpty {
                Image(systemName: "qrcode.viewfinder").font(.system(size: 68)).foregroundStyle(.indigo).padding(.top, 20)
                Text("Выберите снимок с QR-кодом").font(.headline)
            }
            HStack {
                PhotosPicker(selection: $picked, matching: .images) { Label("Фото", systemImage: "photo") }
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button("Камера", systemImage: "camera") {
                        Task {
                            if await AVCaptureDevice.requestAccess(for: .video) { camera = true }
                            else { error = "Разрешите доступ к камере в настройках iPhone." }
                        }
                    }
                }
            }.buttonStyle(.borderedProminent).disabled(reading)
            if let photo {
                Button("Снимок из сообщения") { Task { await recognize { photo } } }.disabled(reading)
            }
            if reading { ProgressView() }
            if let error { Text(error).font(.footnote).foregroundStyle(.secondary) }
            ForEach(results.indices, id: \.self) { i in
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: results[i]).textSelection(.enabled).font(.callout)
                    Button("Скопировать", systemImage: "doc.on.doc") { UIPasteboard.general.string = results[i] }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    .background(.background.opacity(0.65), in: .rect(cornerRadius: 13))
            }
            Text("Содержимое видно только вам. Ссылки не открываются автоматически.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func recognize(_ load: () async throws -> Data?) async {
        guard !reading else { return }
        reading = true
        results = []
        error = nil
        defer { reading = false }
        do {
            guard let data = try await load() else { throw SuperGemError("Не удалось прочитать фото.") }
            results = try await Task.detached(priority: .userInitiated) { try QRCodec.read(data) }.value
        } catch { self.error = error.localizedDescription }
    }
}

private struct CaptureQR: UIViewControllerRepresentable {
    let finish: (Data?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(owner: self) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let owner: CaptureQR
        init(owner: CaptureQR) { self.owner = owner }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { owner.finish(nil) }
        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            owner.finish((info[.originalImage] as? UIImage)?.jpegData(compressionQuality: 0.9))
        }
    }
}
