import Foundation

func cfmotoNegotiationSmoke() throws {
    func body(_ width: UInt16, _ height: UInt16, _ fps: UInt32 = 30, _ codec: UInt32 = 2) -> Data {
        var data = Data(); data.appendLE(width); data.appendLE(height); data.appendLE(fps); data.appendLE(codec); return data
    }
    let five = PxcConnection.MediaSize(width: 800, height: 384, fps: 30)
    let six = PxcConnection.MediaSize(width: 1024, height: 512, fps: 30)

    // 正常配置：按 16 对齐，无异常提示
    let fiveResult = try PxcConnection.validatedMediaConfiguration(body(800, 386), fallback: five)
    precondition(fiveResult.size == five && fiveResult.notes.isEmpty && fiveResult.codec == 2)
    let sixResult = try PxcConnection.validatedMediaConfiguration(body(1024, 515), fallback: six)
    precondition(sixResult.size == six && sixResult.notes.isEmpty)

    // 尺寸不像有效值（字段布局对不上，或字节序不同）：不抛错，退回预设尺寸继续
    let garbage = try PxcConnection.validatedMediaConfiguration(body(2, 0, 0x1e00_0000, 1), fallback: five)
    precondition(garbage.size == five && !garbage.notes.isEmpty)
    // 帧率为 0 或超范围：用预设帧率
    let noFPS = try PxcConnection.validatedMediaConfiguration(body(800, 384, 0), fallback: five)
    precondition(noFPS.size.fps == 30 && !noFPS.notes.isEmpty)
    // 没见过的编码器：按 H.264 归一化
    let unknownCodec = try PxcConnection.validatedMediaConfiguration(body(800, 384, 30, 3), fallback: five)
    precondition(unknownCodec.codec == 2 && !unknownCodec.notes.isEmpty)
    // 原文十六进制必须完整，日志才有意义
    precondition(unknownCodec.raw == "200380011e00000003000000")

    // 连宽高都没有的载荷仍然拒绝
    do {
        _ = try PxcConnection.validatedMediaConfiguration(Data([0, 1, 2, 3]), fallback: five)
        fatalError("Accepted truncated PXC media configuration")
    } catch TailingError.protocolFailure { }

    print("PASS: 春风媒体配置解析（16 对齐、异常回退、编码器归一化、原文十六进制）")
}
