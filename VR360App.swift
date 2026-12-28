import SwiftUI
import PhotosUI
import Photos
import AVFoundation
import Metal
import MetalPerformanceShaders

@main
struct VR360App: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

// MARK: - İnterfeys

struct ContentView: View {
    @State private var item: PhotosPickerItem?
    @State private var fov: Double = 110
    @State private var progress: Double = 0
    @State private var busy = false
    @State private var status = "Video seç, qalanı avtomatikdir."

    var body: some View {
        VStack(spacing: 24) {
            Text("VR 360 Çevirici").font(.largeTitle.bold())

            VStack {
                Text("Videonun görünüş bucağı: \(Int(fov))°")
                Slider(value: $fov, in: 70...150, step: 5)
            }
            .disabled(busy)

            PhotosPicker(selection: $item, matching: .videos) {
                Label("Video seç", systemImage: "video.badge.plus")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(busy)

            if busy { ProgressView(value: progress) }
            Text(status).multilineTextAlignment(.center)
        }
        .padding()
        .onChange(of: item) { _, newItem in
            guard let newItem else { return }
            Task { await process(newItem) }
        }
    }

    private func process(_ picked: PhotosPickerItem) async {
        busy = true
        progress = 0
        status = "Video hazırlanır..."
        UIApplication.shared.isIdleTimerDisabled = true
        var temporary: [URL] = []
        defer {
            busy = false
            item = nil
            UIApplication.shared.isIdleTimerDisabled = false
            temporary.forEach { try? FileManager.default.removeItem(at: $0) }
        }
        do {
            guard let movie = try await picked.loadTransferable(type: Movie.self) else {
                throw VRError("Video açılmadı.")
            }
            temporary.append(movie.url)
            let output = FileManager.default.temporaryDirectory
                .appendingPathComponent("VR360-\(UUID().uuidString).mp4")
            temporary.append(output)

            status = "360° formatına çevrilir... Tətbiqi bağlama."
            try await Converter().convert(input: movie.url, output: output, fov: Float(fov)) { value in
                Task { @MainActor in progress = value }
            }
            try SphericalMetadata.inject(into: output)

            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: output, options: nil)
            }
            status = "Hazırdır! 360° video Foto qalereyasında saxlanıldı."
        } catch {
            status = "Xəta: \(error.localizedDescription)"
        }
    }
}

nonisolated struct Movie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + "." + received.file.pathExtension)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return Movie(url: copy)
        }
    }
}

nonisolated struct VRError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// MARK: - Çevirmə

nonisolated final class Converter: @unchecked Sendable {
    private let width = 3840
    private let height = 1920

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    kernel void equirect(texture2d<float, access::sample> src [[texture(0)]],
                         texture2d<float, access::sample> blurred [[texture(1)]],
                         texture2d<float, access::write> dst [[texture(2)]],
                         constant float &fov [[buffer(0)]],
                         uint2 id [[thread_position_in_grid]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float2 uv = (float2(id) + 0.5) / float2(dst.get_width(), dst.get_height());
        float lon = (uv.x - 0.5) * 2.0 * M_PI_F;
        float lat = (0.5 - uv.y) * M_PI_F;
        float3 d = float3(cos(lat) * sin(lon), sin(lat), cos(lat) * cos(lon));

        // Arxa fon: videonun bulanıq və tünd davamı (tikiş görünmür)
        float2 bgUV = float2(abs(lon) / M_PI_F, uv.y);
        float4 color = float4(blurred.sample(s, bgUV).rgb * 0.45, 1.0);

        // Ön tərəf: orijinal video virtual ekranda
        if (d.z > 0.0) {
            float2 p = d.xy / d.z;
            float aspect = float(src.get_width()) / float(src.get_height());
            float longSide = tan(fov * 0.5);
            float2 half_size = aspect >= 1.0
                ? float2(longSide, longSide / aspect)
                : float2(longSide * aspect * 0.8, longSide * 0.8);
            float2 q = p / half_size;
            float edge = max(abs(q.x), abs(q.y));
            if (edge < 1.0) {
                float4 video = src.sample(s, float2(q.x * 0.5 + 0.5, 0.5 - q.y * 0.5));
                color = mix(video, color, smoothstep(0.96, 1.0, edge));
            }
        }
        dst.write(float4(color.rgb, 1.0), id);
    }
    """

    func convert(input: URL, output: URL, fov: Float,
                 progress: @escaping @Sendable (Double) -> Void) async throws {
        let asset = AVURLAsset(url: input)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard !videoTracks.isEmpty else { throw VRError("Faylda video yoxdur.") }
        let duration = try await asset.load(.duration).seconds

        // Telefonun şaquli/üfüqi istiqaməti və HDR rəngləri burada düzəlir
        let composition = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset)
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        let bgra: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]

        let reader = try AVAssetReader(asset: asset)
        let videoOut = AVAssetReaderVideoCompositionOutput(videoTracks: videoTracks, videoSettings: bgra)
        videoOut.videoComposition = composition
        reader.add(videoOut)

        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = false   // metadata üçün moov sonda qalmalıdır

        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 40_000_000],
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ])
        videoIn.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ])
        writer.add(videoIn)

        var audioOut: AVAssetReaderTrackOutput?
        var audioIn: AVAssetWriterInput?
        if let track = audioTracks.first {
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2
            ])
            let inp = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000
            ])
            inp.expectsMediaDataInRealTime = false
            reader.add(out)
            writer.add(inp)
            audioOut = out
            audioIn = inp
        }

        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { throw VRError("Metal dəstəklənmir.") }
        let library = try await device.makeLibrary(source: Self.shader, options: nil)
        guard let function = library.makeFunction(name: "equirect") else { throw VRError("Shader tapılmadı.") }
        let pipeline = try await device.makeComputePipelineState(function: function)

        var cacheRef: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cacheRef)
        guard let cache = cacheRef else { throw VRError("Tekstura keşi yaranmadı.") }

        let smallDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 48, height: 27, mipmapped: false)
        smallDesc.usage = [.shaderRead, .shaderWrite]
        guard let small = device.makeTexture(descriptor: smallDesc) else { throw VRError("Yaddaş çatmır.") }
        let scaler = MPSImageLanczosScale(device: device)

        guard reader.startReading() else { throw reader.error ?? VRError("Video oxunmadı.") }
        guard writer.startWriting() else { throw writer.error ?? VRError("Yazmaq alınmadı.") }
        writer.startSession(atSourceTime: .zero)

        let width = self.width, height = self.height

        @Sendable func render(_ sample: CMSampleBuffer) -> Bool {
            guard let source = CMSampleBufferGetImageBuffer(sample),
                  let pool = adaptor.pixelBufferPool else { return false }
            var targetRef: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &targetRef)
            guard let target = targetRef else { return false }

            func wrap(_ buffer: CVPixelBuffer) -> CVMetalTexture? {
                var texture: CVMetalTexture?
                CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .bgra8Unorm,
                    CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &texture)
                return texture
            }
            guard let a = wrap(source), let b = wrap(target),
                  let src = CVMetalTextureGetTexture(a),
                  let dst = CVMetalTextureGetTexture(b),
                  let commands = queue.makeCommandBuffer() else { return false }

            scaler.encode(commandBuffer: commands, sourceTexture: src, destinationTexture: small)

            guard let encoder = commands.makeComputeCommandEncoder() else { return false }
            var radians = fov * .pi / 180
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(src, index: 0)
            encoder.setTexture(small, index: 1)
            encoder.setTexture(dst, index: 2)
            encoder.setBytes(&radians, length: MemoryLayout<Float>.size, index: 0)
            encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            encoder.endEncoding()
            commands.commit()
            commands.waitUntilCompleted()
            withExtendedLifetime((a, b)) {}

            let time = CMSampleBufferGetPresentationTimeStamp(sample)
            if duration > 0 { progress(min(time.seconds / duration, 1)) }
            return adaptor.append(target, withPresentationTime: time)
        }

        // Video və səs eyni vaxtda yazılır
        let group = DispatchGroup()

        func pump(_ input: AVAssetWriterInput, label: String, next: @escaping () -> Bool) {
            group.enter()
            var done = false
            input.requestMediaDataWhenReady(on: DispatchQueue(label: label)) {
                while !done && input.isReadyForMoreMediaData {
                    if !autoreleasepool(invoking: next) {
                        done = true
                        input.markAsFinished()
                        group.leave()
                    }
                }
            }
        }

        pump(videoIn, label: "video") {
            guard let sample = videoOut.copyNextSampleBuffer() else { return false }
            return render(sample)
        }
        if let audioOut, let audioIn {
            pump(audioIn, label: "audio") {
                guard let sample = audioOut.copyNextSampleBuffer() else { return false }
                return audioIn.append(sample)
            }
        }

        await withCheckedContinuation { continuation in
            group.notify(queue: .global()) { continuation.resume() }
        }

        if reader.status != .completed {
            reader.cancelReading()
            writer.cancelWriting()
            throw reader.error ?? writer.error ?? VRError("Çevirmə yarımçıq qaldı.")
        }
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? VRError("Fayl yazılmadı.") }
    }
}

// MARK: - 360° metadata (YouTube və pleyerlər videonu 360 kimi tanısın)

nonisolated enum SphericalMetadata {
    static func inject(into url: URL) throws {
        var data = try Data(contentsOf: url)

        func number(_ offset: Int, _ count: Int) -> Int {
            data[offset..<offset + count].reduce(0) { $0 << 8 | Int($1) }
        }
        func boxes(_ start: Int, _ end: Int) -> [(type: String, start: Int, size: Int)] {
            var result: [(type: String, start: Int, size: Int)] = []
            var i = start
            while i + 8 <= end {
                var size = number(i, 4)
                if size == 1 { size = number(i + 8, 8) }
                if size == 0 { size = end - i }
                if size < 8 || i + size > end { break }
                let type = String(decoding: data[i + 4..<i + 8], as: UTF8.self)
                result.append((type, i, size))
                i += size
            }
            return result
        }

        let top = boxes(0, data.count)
        guard let moov = top.first(where: { $0.type == "moov" }),
              let mdat = top.first(where: { $0.type == "mdat" }),
              moov.start > mdat.start else { throw VRError("MP4 quruluşu gözlənilməzdir.") }

        let videoTrak = boxes(moov.start + 8, moov.start + moov.size)
            .filter { $0.type == "trak" }
            .first { trak in
                guard let mdia = boxes(trak.start + 8, trak.start + trak.size).first(where: { $0.type == "mdia" }),
                      let hdlr = boxes(mdia.start + 8, mdia.start + mdia.size).first(where: { $0.type == "hdlr" })
                else { return false }
                return String(decoding: data[hdlr.start + 16..<hdlr.start + 20], as: UTF8.self) == "vide"
            }
        guard let trak = videoTrak else { throw VRError("Video treki tapılmadı.") }

        let xml = """
        <?xml version="1.0"?><rdf:SphericalVideo xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" \
        xmlns:GSpherical="http://ns.google.com/videos/1.0/spherical/">\
        <GSpherical:Spherical>true</GSpherical:Spherical>\
        <GSpherical:Stitched>true</GSpherical:Stitched>\
        <GSpherical:StitchingSoftware>VR360App</GSpherical:StitchingSoftware>\
        <GSpherical:ProjectionType>equirectangular</GSpherical:ProjectionType>\
        </rdf:SphericalVideo>
        """
        let uuid: [UInt8] = [0xff, 0xcc, 0x82, 0x63, 0xf8, 0x55, 0x4a, 0x93,
                             0x88, 0x14, 0x58, 0x7a, 0x02, 0x52, 0x1f, 0xdd]

        func bytes(_ value: Int) -> Data {
            withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) }
        }
        var box = bytes(8 + uuid.count + xml.utf8.count)
        box.append(contentsOf: Array("uuid".utf8))
        box.append(contentsOf: uuid)
        box.append(contentsOf: Array(xml.utf8))

        data.replaceSubrange(trak.start..<trak.start + 4, with: bytes(trak.size + box.count))
        data.replaceSubrange(moov.start..<moov.start + 4, with: bytes(moov.size + box.count))
        data.insert(contentsOf: box, at: trak.start + trak.size)
        try data.write(to: url)
    }
}
