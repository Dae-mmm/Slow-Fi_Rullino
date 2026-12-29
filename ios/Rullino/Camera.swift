import AVFoundation
import SwiftUI
import UIKit

/// Fotocamera posteriore: anteprima "pulita" come un mirino ottico e scatto su file.
final class CameraController: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "rullino.camera")
    private(set) var device: AVCaptureDevice?
    private var configured = false
    private var pending: [Int64: (URL, (Bool) -> Void)] = [:]
    private var rotation: AVCaptureDevice.RotationCoordinator?
    weak var previewLayer: AVCaptureVideoPreviewLayer? { didSet { attachRotation() } }

    @Published var authorized: Bool?
    /// Messa a fuoco: nil = AF; altrimenti posizione della lente (0 = vicinissimo, 1 = lontano/∞).
    @Published var manualFocus: Float?
    /// Si sta girando la ghiera: mirino ingrandito e bordi a fuoco colorati (focus peaking).
    @Published var focusTurning = false { didSet { peakingOn = focusTurning; if !focusTurning { peaking = nil } } }
    @Published private(set) var peaking: CGImage?
    @Published private(set) var supportsManualFocus = false
    private let video = AVCaptureVideoDataOutput()
    private let videoQueue = DispatchQueue(label: "rullino.peaking")
    private var peakingOn = false
    private var lastPeak: CFTimeInterval = 0
    /// Nessuna fotocamera (il simulatore di Xcode): si scatta su una scena disegnata, per provare tutto il resto.
    @Published private(set) var simulated = false
    /// Fattore di zoom che corrisponde all'obiettivo principale (24 mm circa).
    @Published private(set) var baseZoom: CGFloat = 1
    @Published private(set) var maxZoom: CGFloat = 1
    /// Luce della scena (EV a ISO 100) letta dall'esposizione automatica del telefono: è l'esposimetro.
    @Published private(set) var ev100: Double?
    private var meterTimer: Timer?
    /// Uno scatto a tempo vero ha messo l'esposizione in manuale: va rimessa in automatico dopo.
    private var manualPending = false

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            authorized = true
            run()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async {
                    self.authorized = ok
                    if ok { self.run() }
                }
            }
        default:
            authorized = false
        }
    }

    func stop() {
        queue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    private func run() {
        queue.async {
            if !self.configured { self.configure() }
            if !self.session.isRunning { self.session.startRunning() }
        }
    }

    private func configure() {
        session.beginConfiguration()
        session.sessionPreset = .photo
        let types: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .back).devices.first
        guard let cam = found, let input = try? AVCaptureDeviceInput(device: cam), session.canAddInput(input) else {
            session.commitConfiguration()
            configured = true
            DispatchQueue.main.async { self.simulated = true; self.ev100 = 12; self.maxZoom = 135 / 24 }
            return
        }
        session.addInput(input)
        if session.canAddOutput(output) { session.addOutput(output) }
        output.maxPhotoQualityPrioritization = .quality
        // Fotogrammi dell'anteprima per il focus peaking: elaborati solo mentre si gira la ghiera.
        video.alwaysDiscardsLateVideoFrames = true
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        video.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(video) { session.addOutput(video) }
        session.commitConfiguration()
        device = cam
        configured = true

        // Sui dispositivi con più obiettivi lo zoom 1 è il grandangolo spinto: partiamo dal principale.
        let base = cam.virtualDeviceSwitchOverVideoZoomFactors.first.map { CGFloat(truncating: $0) } ?? 1
        let top = min(cam.maxAvailableVideoZoomFactor, base * 135 / 24)
        try? cam.lockForConfiguration()
        cam.videoZoomFactor = base
        cam.unlockForConfiguration()
        let manual = cam.isLockingFocusWithCustomLensPositionSupported
        DispatchQueue.main.async {
            self.supportsManualFocus = manual
            self.baseZoom = base
            self.maxZoom = max(top, base)
            self.attachRotation()
            self.meterTimer?.invalidate()
            self.meterTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                guard let self, let d = self.device, d.exposureMode != .custom else { return }
                let t = CMTimeGetSeconds(d.exposureDuration)
                let iso = Double(d.iso), n = Double(d.lensAperture)
                guard t > 0, iso > 0, n > 0 else { return }
                // exposureTargetOffset: di quanto l'immagine è sotto (−) o sopra (+) l'esposizione giusta,
                // per esempio di notte quando il telefono è arrivato al limite di tempo e ISO.
                let offset = VirtualCamera.deadZone(Double(d.exposureTargetOffset))
                self.ev100 = VirtualCamera.ev100(seconds: t, fNumber: n, iso: iso) + Double(offset)
            }
        }
    }

    private func attachRotation() {
        guard let device, let layer = previewLayer else { return }
        let rc = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
        rotation = rc
        layer.connection?.videoRotationAngle = rc.videoRotationAngleForHorizonLevelPreview
        alignVideo(rc.videoRotationAngleForHorizonLevelPreview)
    }

    /// I fotogrammi del peaking girati come l'anteprima, così i bordi colorati cadono sugli oggetti.
    private func alignVideo(_ angle: CGFloat) {
        queue.async {
            guard let c = self.video.connection(with: .video), c.isVideoRotationAngleSupported(angle) else { return }
            c.videoRotationAngle = angle
        }
    }

    func refreshPreviewRotation() {
        guard let rc = rotation, let c = previewLayer?.connection else { return }
        let a = rc.videoRotationAngleForHorizonLevelPreview
        if c.isVideoRotationAngleSupported(a) { c.videoRotationAngle = a }
        alignVideo(a)
    }

    /* ---------------- Messa a fuoco ---------------- */

    /// Ghiera: nil torna all'AF continuo, un valore blocca la lente lì.
    func setFocus(_ lens: Float?) {
        queue.async {
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            if let lens, d.isLockingFocusWithCustomLensPositionSupported {
                d.setFocusModeLocked(lensPosition: min(max(lens, 0), 1), completionHandler: nil)
            } else if d.isFocusModeSupported(.continuousAutoFocus) {
                d.focusMode = .continuousAutoFocus
            }
            d.unlockForConfiguration()
        }
    }

    /// Tocco sul mirino: AF (ed esposizione) sul punto toccato, poi resta lì finché non tocchi altrove.
    func focus(at layerPoint: CGPoint) {
        guard let layer = previewLayer else { return }
        let p = layer.captureDevicePointConverted(fromLayerPoint: layerPoint)
        manualFocus = nil
        queue.async {
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = p }
            if d.isFocusModeSupported(.autoFocus) { d.focusMode = .autoFocus }
            if d.isExposurePointOfInterestSupported, d.exposureMode != .custom {
                d.exposurePointOfInterest = p
                if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            }
            d.unlockForConfiguration()
        }
    }

    /// Focus peaking, come sulle Sony: cerca i bordi più netti (alto contrasto tra pixel vicini,
    /// cioè a fuoco) su una versione rimpicciolita del fotogramma e li colora.
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard peakingOn else { return }
        let now = CACurrentMediaTime()
        guard now - lastPeak > 0.09, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastPeak = now
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let rs = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let y = base.assumingMemoryBound(to: UInt8.self)
        let step = max(2, w / 320)
        let ow = w / step, oh = h / step
        guard ow > 2, oh > 2 else { return }
        var grad = [Int32](repeating: 0, count: ow * oh)
        var sum = 0
        for oy in 1..<(oh - 1) {
            let row = oy * step * rs
            for ox in 1..<(ow - 1) {
                let i = row + ox * step
                let gx = Int(y[i + step]) - Int(y[i - step])
                let gy = Int(y[i + step * rs]) - Int(y[i - step * rs])
                let g = abs(gx) + abs(gy)
                grad[oy * ow + ox] = Int32(g)
                sum += g
            }
        }
        let thr = Int32(max(48, sum / (ow * oh) * 5))
        var px = [UInt32](repeating: 0, count: ow * oh)
        // RGBA premoltiplicato, little endian: parola RGBA (R in alto) → arancio della luce rossa.
        for i in 0..<px.count where grad[i] > thr { px[i] = 0xFF5A2EFF }
        let img: CGImage? = px.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: ow, height: oh, bitsPerComponent: 8, bytesPerRow: ow * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
            return ctx.makeImage()
        }
        DispatchQueue.main.async { if self.focusTurning { self.peaking = img } }
    }

    /// Focale equivalente (24–135 mm) → fattore di zoom del dispositivo.
    func setFocal(_ mm: CGFloat) {
        let z = min(max(baseZoom * mm / 24, baseZoom), maxZoom)
        queue.async {
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            d.videoZoomFactor = z
            d.unlockForConfiguration()
        }
    }

    var maxFocal: CGFloat { 24 * maxZoom / max(baseZoom, 0.01) }

    /// Scatta. Con seconds il tempo è vero: il sensore resta aperto per quel tempo (nei limiti del telefono)
    /// e gli ISO portano la foto a un'esposizione media, così il mosso è giusto e la pellicola resta simulata.
    func capture(to url: URL, seconds: Double? = nil, done: @escaping (Bool) -> Void) {
        let angle = rotation?.videoRotationAngleForHorizonLevelCapture
        if simulated {
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = (try? SimulatedScene.jpeg().write(to: url, options: .atomic)) != nil
                DispatchQueue.main.async { done(ok) }
            }
            return
        }
        queue.async {
            guard self.configured, self.device != nil else { DispatchQueue.main.async { done(false) }; return }
            if let seconds, let d = self.device, d.isExposureModeSupported(.custom), (try? d.lockForConfiguration()) != nil {
                let f = d.activeFormat
                let tAuto = CMTimeGetSeconds(d.exposureDuration), isoAuto = Double(d.iso)
                let offset = Double(VirtualCamera.deadZone(Double(d.exposureTargetOffset)))
                let t = min(max(seconds, CMTimeGetSeconds(f.minExposureDuration)), CMTimeGetSeconds(f.maxExposureDuration))
                let iso = Float(min(max(isoAuto * tAuto / t * pow(2, -offset), Double(f.minISO)), Double(f.maxISO)))
                let sem = DispatchSemaphore(value: 0)
                d.setExposureModeCustom(duration: CMTime(seconds: t, preferredTimescale: 1_000_000), iso: iso) { _ in sem.signal() }
                d.unlockForConfiguration()
                _ = sem.wait(timeout: .now() + 3)
                self.manualPending = true
            }
            if let a = angle, let c = self.output.connection(with: .video), c.isVideoRotationAngleSupported(a) {
                c.videoRotationAngle = a
            }
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            // Bilanciata: lo scatto parte subito invece di aspettare l'elaborazione pesante.
            settings.photoQualityPrioritization = .balanced
            self.pending[settings.uniqueID] = (url, done)
            self.output.capturePhoto(with: settings, delegate: self)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let id = photo.resolvedSettings.uniqueID
        queue.async {
            guard let (url, done) = self.pending.removeValue(forKey: id) else { return }
            var ok = false
            if error == nil, let d = photo.fileDataRepresentation() {
                ok = (try? d.write(to: url, options: .atomic)) != nil
            }
            if self.manualPending, let d = self.device, (try? d.lockForConfiguration()) != nil {
                d.exposureMode = .continuousAutoExposure
                d.unlockForConfiguration()
                self.manualPending = false
            }
            DispatchQueue.main.async { done(ok) }
        }
    }
}

/// Vista di anteprima.
struct CameraPreview: UIViewRepresentable {
    let camera: CameraController

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        var onLayout: (() -> Void)?
        override func layoutSubviews() { super.layoutSubviews(); onLayout?() }
    }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.backgroundColor = .black
        v.previewLayer.session = camera.session
        v.previewLayer.videoGravity = .resizeAspectFill
        camera.previewLayer = v.previewLayer
        v.onLayout = { [weak camera] in camera?.refreshPreviewRotation() }
        return v
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}

/// La scena finta del simulatore: cielo, sole, colline e una casetta, ogni scatto un po' diverso.
enum SimulatedScene {
    static let size = CGSize(width: 2016, height: 1512)

    static func image(seed: UInt64 = UInt64(Date().timeIntervalSince1970 * 10)) -> UIImage {
        var s = seed | 1
        func rnd() -> CGFloat { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return CGFloat(s % 10_000) / 10_000 }
        let f = UIGraphicsImageRendererFormat(); f.scale = 1
        return UIGraphicsImageRenderer(size: size, format: f).image { ctx in
            let c = ctx.cgContext, w = size.width, h = size.height
            let hue = 0.55 + rnd() * 0.08
            let sky = [UIColor(hue: hue, saturation: 0.55, brightness: 0.95, alpha: 1).cgColor,
                       UIColor(hue: 0.08, saturation: 0.35, brightness: 1, alpha: 1).cgColor] as CFArray
            c.drawLinearGradient(CGGradient(colorsSpace: nil, colors: sky, locations: [0, 1])!,
                                 start: .zero, end: CGPoint(x: 0, y: h * 0.62), options: [.drawsAfterEndLocation])
            UIColor(hue: 0.11, saturation: 0.6, brightness: 1, alpha: 1).setFill()
            let r = h * (0.07 + rnd() * 0.04)
            c.fillEllipse(in: CGRect(x: w * (0.15 + rnd() * 0.7) - r, y: h * (0.12 + rnd() * 0.2) - r, width: r * 2, height: r * 2))
            for layer in 0..<3 {
                let base = h * (0.55 + CGFloat(layer) * 0.12)
                UIColor(hue: 0.28 + CGFloat(layer) * 0.04, saturation: 0.5, brightness: 0.65 - CGFloat(layer) * 0.15, alpha: 1).setFill()
                let p = UIBezierPath(); p.move(to: CGPoint(x: 0, y: h))
                var x: CGFloat = 0
                p.addLine(to: CGPoint(x: 0, y: base))
                while x < w { x += w / 6; p.addQuadCurve(to: CGPoint(x: x, y: base + (rnd() - 0.5) * h * 0.08),
                                                       controlPoint: CGPoint(x: x - w / 12, y: base - rnd() * h * 0.12)) }
                p.addLine(to: CGPoint(x: w, y: h)); p.close(); p.fill()
            }
            let hx = w * (0.2 + rnd() * 0.6), hy = h * 0.7, hw = w * 0.09
            UIColor(red: 0.93, green: 0.88, blue: 0.8, alpha: 1).setFill()
            c.fill(CGRect(x: hx, y: hy, width: hw, height: hw * 0.75))
            UIColor(red: 0.7, green: 0.2, blue: 0.15, alpha: 1).setFill()
            let roof = UIBezierPath(); roof.move(to: CGPoint(x: hx - hw * 0.1, y: hy)); roof.addLine(to: CGPoint(x: hx + hw / 2, y: hy - hw * 0.5))
            roof.addLine(to: CGPoint(x: hx + hw * 1.1, y: hy)); roof.close(); roof.fill()
        }
    }

    static func jpeg() -> Data { image().jpegData(compressionQuality: 0.92) ?? Data() }
}
