import Foundation
import VideoToolbox
import CoreVideo

/// H.264 kodlayici (VideoToolbox).
///
/// `VideoDecoder`'in gonderme tarafi. Mac kamerasindan gelen kareleri
/// H.264'e ceviriyor ve Annex-B (00 00 00 01 baslikli) birimler olarak
/// veriyor — telefon tarafindaki cozucunun bekledigi bicim de bu.
///
/// SPS/PPS'i HER ANAHTAR KAREYLE gonderiyoruz. Varsayilan olarak
/// VideoToolbox parametreleri yalniz bir kez, kodlama basinda veriyor;
/// ama karsi taraf araya sonradan katilirsa (ya da o ilk paketi
/// kaybederse) cozucusunu HIC kuramaz ve goruntu HIC gelmez. Anahtar
/// kare basina tekrar gondermek bunu cozuyor.
public final class VideoEncoder {

    private var session: VTCompressionSession?
    private let width: Int32
    private let height: Int32

    /// Kodlanan her birim (Annex-B). Ana is parcaciginda DEGIL.
    public var onEncoded: (([UInt8]) -> Void)?

    public init(width: Int = 640, height: Int = 480) {
        self.width = Int32(width)
        self.height = Int32(height)
    }

    public func start(fps: Int = 24, bitrate: Int = 800_000) {
        stop()
        var s: VTCompressionSession?
        let st = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width, height: height,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil,
            compressionSessionOut: &s)
        guard st == noErr, let session = s else {
            Log.write("kodlayıcı kurulamadı: \(st)"); return
        }
        self.session = session

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime,
                             value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(session,
                             key: kVTCompressionPropertyKey_AllowFrameReordering,
                             value: kCFBooleanFalse)     // B-kare yok: gecikme
        // Anahtar kare araligi: paket kaybi bir kareyi bozdugunda goruntu
        // bir sonraki anahtar kareye kadar bozuk kaliyor. Iki saniye,
        // bozuklugun omrunu sinirliyor. Android tarafiyla ayni.
        VTSessionSetProperty(session,
                             key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                             value: NSNumber(value: fps * 2))
        VTSessionSetProperty(session,
                             key: kVTCompressionPropertyKey_AverageBitRate,
                             value: NSNumber(value: bitrate))
        VTSessionSetProperty(session,
                             key: kVTCompressionPropertyKey_ExpectedFrameRate,
                             value: NSNumber(value: fps))
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    public func stop() {
        guard let s = session else { return }
        VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(s)
        session = nil
    }

    private var frameCount: Int64 = 0

    public func encode(_ pixelBuffer: CVPixelBuffer) {
        guard let session else { return }
        let pts = CMTime(value: frameCount, timescale: 24)
        frameCount += 1
        VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
            duration: .invalid, frameProperties: nil,
            infoFlagsOut: nil) { [weak self] status, _, sample in
            guard status == noErr, let sample, let self else { return }
            self.emit(sample)
        }
    }

    /// CMSampleBuffer -> Annex-B. VideoToolbox ciktisi AVCC (uzunluk
    /// onekli); telefon Annex-B (baslangic kodu) bekliyor, ceviriyoruz.
    private func emit(_ sample: CMSampleBuffer) {
        let isKeyframe = !CFArrayGetCount(CMSampleBufferGetSampleAttachmentsArray(
            sample, createIfNecessary: false) ?? [] as CFArray).isZero
            ? isKey(sample) : true

        var out: [UInt8] = []

        // Anahtar karede SPS/PPS'i ONE koy: karsi taraf cozucusunu
        // ancak bunlarla kurabiliyor ve araya sonradan katilan taraf
        // ilk paketleri gormemis olabilir.
        if isKeyframe, let fmt = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil) == noErr, let ptr {
                    out.append(contentsOf: [0, 0, 0, 1])
                    out.append(contentsOf: UnsafeBufferPointer(start: ptr, count: size))
                }
            }
        }

        guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
        var length = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &length,
                                          dataPointerOut: &dataPtr) == noErr,
              let dataPtr else { return }
        let bytes = UnsafeRawPointer(dataPtr).assumingMemoryBound(to: UInt8.self)

        // AVCC: her birim 4 baytlik uzunlukla basliyor. Uzunlugu
        // baslangic koduyla degistiriyoruz.
        var i = 0
        while i + 4 <= length {
            let n = Int(bytes[i]) << 24 | Int(bytes[i + 1]) << 16
                  | Int(bytes[i + 2]) << 8 | Int(bytes[i + 3])
            i += 4
            guard n > 0, i + n <= length else { break }
            out.append(contentsOf: [0, 0, 0, 1])
            out.append(contentsOf: UnsafeBufferPointer(start: bytes + i, count: n))
            i += n
        }
        if !out.isEmpty { onEncoded?(out) }
    }

    private func isKey(_ sample: CMSampleBuffer) -> Bool {
        guard let arr = CMSampleBufferGetSampleAttachmentsArray(
            sample, createIfNecessary: false),
              CFArrayGetCount(arr) > 0 else { return true }
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFDictionary.self)
        // "NotSync" yoksa ya da false ise anahtar kare.
        let key = Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque()
        var value: UnsafeRawPointer?
        if CFDictionaryGetValueIfPresent(dict, key, &value), let value {
            return !CFBooleanGetValue(unsafeBitCast(value, to: CFBoolean.self))
        }
        return true
    }
}

private extension Int {
    var isZero: Bool { self == 0 }
}
