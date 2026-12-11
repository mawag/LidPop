import SwiftUI

// 主视觉造型的纯数据描述。新增一个型号，通常只需要在这里加一份 spec，
// 再到 HeadphoneVisualCatalog 里登记一条映射，渲染代码不用动。
// 所有坐标都在 616×356 的设计画布内（弹窗里按 0.5 倍缩放成 308×178）。

// MARK: - 视角参数

/// 机位与运动幅度：同一套渲染器换一组参数，就是不同型号的观看角度
struct HeroCamera: Equatable {
    /// 主体中心相对画布中线下移多少
    var centerYOffset: Double = 46
    /// 声场中心相对主体中心的偏移
    var auraYOffset: Double = -34
    /// 耳机从盒里升起的高度
    var budLift: Double = 66
    /// 左右耳机距中线的距离，以及升起过程中额外张开的量
    var budSpread: Double = 42
    var budSpreadGrow: Double = 5
    /// 耳机缩放与外倾角
    var budScale: Double = 1.18
    var budTiltDegrees: Double = 4.5
    /// 悬浮呼吸幅度
    var floatAmplitude: Double = 3.8
    var breathAmplitude: Double = 1.6
    /// 开盖后最终陈列机位相对初始机位的变化
    var showcase = ShowcaseCamera()
}

struct ShowcaseCamera: Equatable {
    var caseShrink: Double = 0.16
    var caseDrop: Double = 26
    var extraLift: Double = 26
    var extraSpread: Double = 16
    var extraScale: Double = 0.24
    var extraTiltDegrees: Double = 4
}

// MARK: - 入耳式 + 充电盒

struct EarbudsCaseSpec: Equatable {
    var shell: CaseShellGeometry
    var bud: EarbudGeometry
    var palette: EarbudsCasePalette
    var camera = HeroCamera()
}

struct CaseShellGeometry: Equatable {
    var bodyWidth: Double
    var bodyHeight: Double
    var lidHeight: Double
    var bottomCorner: Double
    var backLidOuterRadius: Double
    var backLidInnerRadius: Double
    /// 盒口是平直线（AirPods）还是微弧（小米）
    var flatTopRim: Bool
    /// 中央金属铰链
    var hasCenterHinge: Bool
    var led: CaseLEDStyle
}

enum CaseLEDStyle: Equatable {
    /// 横条灯，距盒口的纵向距离
    case bar(offsetY: Double)
    /// 圆点呼吸灯，距盒口的纵向距离
    case dot(offsetY: Double)
}

struct EarbudGeometry: Equatable {
    var headOffset: CGPoint
    /// 声学腔体的旋转角（弧度）
    var headRotation: Double
    var headRect: CGRect
    /// AirPods 那颗黑色出音网
    var hasMeshVent: Bool
    /// 硅胶耳塞，nil 表示不画
    var earTip: EarTipStyle?
}

struct EarTipStyle: Equatable {
    var colors: [Color]
    /// 耳塞中心深色出音孔，nil 表示不画
    var innerHole: Color?
}

struct EarbudsCasePalette: Equatable {
    var backLidOuter: [Gradient.Stop]
    var backLidInner: [Gradient.Stop]
    var lidDome: [Gradient.Stop]
    var backLidStroke: Color
    var cradle: [Gradient.Stop]
    var cradleWell: Color
    var body: [Gradient.Stop]
    var flankHighlight: FlankHighlight
    var frontLidCap: [Color]
    var stem: [Gradient.Stop]
    var head: [Gradient.Stop]
    var headStroke: Color
    var meshVent: Color = Color(hex: 0x181C24)
    var hinge: [Color] = [Color(hex: 0x9CA3AF), Color(hex: 0xE5E7EB), Color(hex: 0xCBD5E1), Color(hex: 0x94A3B8), Color(hex: 0xD1D5DB)]
    var led: Color = Color(hex: 0x22C55E)
}

/// 盒身两侧竖向釉面高光的白色透明度
struct FlankHighlight: Equatable {
    var leftEdge: Double
    var leftPeak: Double
    var rightPeak: Double
    var rightEdge: Double
}

// MARK: - 头戴式

struct OverEarSpec: Equatable {
    var geometry: OverEarGeometry
    var palette: OverEarPalette
    var camera = HeroCamera(centerYOffset: 2, auraYOffset: 6, floatAmplitude: 2.6)
}

/// 头梁的画法：织网穹顶（AirPods Max 一类）或整体弧梁（Beats Studio Pro 一类）
enum OverEarBandStyle: Equatable {
    case knitCanopy
    case monobody
}

struct OverEarGeometry: Equatable {
    var band: OverEarBandStyle
    /// 整体缩放，头梁加耳罩比盒子高，需要缩小一点才能放进 178pt
    var baseScale: Double = 0.90
    /// 头梁半圆半径和圆心的纵坐标（以耳罩枢轴所在水平线附近为原点）
    var archRadius: Double = 108
    var archCenterY: Double = -18
    /// 头梁两端领口的纵坐标，以及地面阴影的位置
    var collarY: Double = -4
    var shadowY: Double = 138
    /// 伸缩杆长度，以及耳罩舒展时额外伸出多少
    var stemLength: Double
    var stemExtension: Double
    /// 耳罩外形：高度、外壳宽度、内侧耳垫宽度
    var cupHeight: Double
    var shellWidth: Double
    var cushionWidth: Double
    /// 耳罩收纳时的倾角，以及展开后正面 `\ /` 的常态倾角（度）
    var foldAngle: Double = 36
    var restAngle: Double
}

struct OverEarPalette: Equatable {
    /// 头梁：顶部、两侧高光、中段和最暗处
    var archTop: Color
    var archHigh: Color
    var archMid: Color
    var archLow: Color
    /// 头梁外框描边
    var archStroke: Color
    /// 头梁内侧的织网底色（Beats 是内侧软垫）和织网线条
    var canopy: Color
    var canopyMesh: Color
    /// 耳罩外壳渐变
    var cupSpecular: Color
    var cupHigh: Color
    var cupMid: Color
    var cupLow: Color
    var cupStroke: Color
    /// 金属流光扫过时的最大不透明度
    var sheenOpacity: Double
    /// 内侧耳垫渐变
    var cushionHigh: Color
    var cushionMid: Color
    var cushionLow: Color
    /// 右耳罩上的数码表冠，nil 表示没有
    var crown: OverEarCrown?
}

struct OverEarCrown: Equatable {
    var base: Color
    var highlight: Color
}

// MARK: - 内置造型

extension EarbudsCaseSpec {
    /// 小米陶瓷白（Redmi Buds 5 Pro 形态）
    static let xiaomiWhite = EarbudsCaseSpec(
        shell: CaseShellGeometry(
            bodyWidth: 196, bodyHeight: 102, lidHeight: 42, bottomCorner: 54,
            backLidOuterRadius: 46, backLidInnerRadius: 40,
            flatTopRim: false, hasCenterHinge: false, led: .bar(offsetY: 20)
        ),
        bud: .xiaomi(earTip: .silicone(innerHole: nil)),
        palette: EarbudsCasePalette(
            backLidOuter: .whiteBackLid,
            backLidInner: [.init(color: Color(hex: 0xF1EDE6), location: 0), .init(color: Color(hex: 0xE1DBD1), location: 1)],
            lidDome: [.init(color: Color(hex: 0xD5CEC3), location: 0), .init(color: Color(hex: 0xE6E0D6), location: 0.65), .init(color: Color(hex: 0xF3EFE9), location: 1)],
            backLidStroke: .white.opacity(0.85),
            cradle: [.init(color: Color(hex: 0xD2CAC0), location: 0), .init(color: Color(hex: 0xE8E2D8), location: 0.55), .init(color: Color(hex: 0xF5F2EC), location: 1)],
            cradleWell: .lightCradleWell,
            body: .whiteBody,
            flankHighlight: .white,
            frontLidCap: .whiteCap,
            stem: .whiteStem,
            head: .whiteHead,
            headStroke: .white.opacity(0.88)
        )
    )

    /// Apple AirPods Pro
    static let airPodsPro = EarbudsCaseSpec(
        shell: CaseShellGeometry(
            bodyWidth: 204, bodyHeight: 104, lidHeight: 44, bottomCorner: 40,
            backLidOuterRadius: 38, backLidInnerRadius: 32,
            flatTopRim: true, hasCenterHinge: true, led: .dot(offsetY: 28)
        ),
        bud: EarbudGeometry(
            headOffset: CGPoint(x: -1.5, y: -23.5),
            headRotation: -0.32,
            headRect: CGRect(x: -22.0, y: -19.2, width: 44.0, height: 38.4),
            hasMeshVent: true,
            earTip: .silicone(innerHole: Color(hex: 0x3F4754))
        ),
        palette: EarbudsCasePalette(
            backLidOuter: .whiteBackLid,
            backLidInner: [.init(color: Color(hex: 0xF4F6F9), location: 0), .init(color: Color(hex: 0xDDE2EC), location: 1)],
            lidDome: [.init(color: Color(hex: 0xCFD6E2), location: 0), .init(color: Color(hex: 0xE2E7F0), location: 0.65), .init(color: Color(hex: 0xF3F5F8), location: 1)],
            backLidStroke: .white.opacity(0.85),
            cradle: [.init(color: Color(hex: 0xC2CAD8), location: 0), .init(color: Color(hex: 0xDFE5EF), location: 0.55), .init(color: Color(hex: 0xF4F6FA), location: 1)],
            cradleWell: .lightCradleWell,
            body: .whiteBody,
            flankHighlight: .white,
            frontLidCap: .whiteCap,
            stem: .whiteStem,
            head: .whiteHead,
            headStroke: .white.opacity(0.88)
        )
    )

    /// 小米曜石黑
    static let xiaomiBlack = EarbudsCaseSpec(
        shell: CaseShellGeometry(
            bodyWidth: 196, bodyHeight: 102, lidHeight: 42, bottomCorner: 54,
            backLidOuterRadius: 46, backLidInnerRadius: 40,
            flatTopRim: false, hasCenterHinge: false, led: .dot(offsetY: 36)
        ),
        bud: .xiaomi(earTip: nil),
        palette: EarbudsCasePalette(
            backLidOuter: [.init(color: Color(hex: 0x363D4D), location: 0), .init(color: Color(hex: 0x1A1E28), location: 0.35), .init(color: Color(hex: 0x0C0E14), location: 1)],
            backLidInner: [.init(color: Color(hex: 0x1E232E), location: 0), .init(color: Color(hex: 0x10131A), location: 1)],
            lidDome: [.init(color: Color(hex: 0x0A0C10), location: 0), .init(color: Color(hex: 0x181C26), location: 0.75), .init(color: Color(hex: 0x2A3140), location: 1)],
            backLidStroke: .white.opacity(0.38),
            cradle: [.init(color: Color(hex: 0x12151D), location: 0), .init(color: Color(hex: 0x232836), location: 0.6), .init(color: Color(hex: 0x181C26), location: 1)],
            cradleWell: Color.black.opacity(0.52),
            body: [.init(color: Color(hex: 0x303746), location: 0), .init(color: Color(hex: 0x191D26), location: 0.18), .init(color: Color(hex: 0x11141B), location: 0.55), .init(color: Color(hex: 0x1B202B), location: 0.85), .init(color: Color(hex: 0x2B3240), location: 1)],
            flankHighlight: FlankHighlight(leftEdge: 0.06, leftPeak: 0.28, rightPeak: 0.24, rightEdge: 0.05),
            frontLidCap: [Color(hex: 0x3A4252), Color(hex: 0x1D222C), Color(hex: 0x0F1218)],
            stem: [.init(color: Color(hex: 0x101319), location: 0), .init(color: Color(hex: 0x545F73), location: 0.42), .init(color: Color(hex: 0x0C0E13), location: 0.88)],
            head: [.init(color: Color(hex: 0x5A657A), location: 0), .init(color: Color(hex: 0x2B3240), location: 0.3), .init(color: Color(hex: 0x090B10), location: 1)],
            headStroke: .white.opacity(0.22)
        )
    )
}

extension OverEarSpec {
    /// AirPods Max 的几何：织网穹顶 + 镜面伸缩杆，耳罩略高
    private static let airPodsMaxGeometry = OverEarGeometry(
        band: .knitCanopy,
        stemLength: 15, stemExtension: 4,
        cupHeight: 128, shellWidth: 35, cushionWidth: 40,
        restAngle: 26.5
    )

    /// Beats Studio Pro 的几何：整体弧梁，耳罩略宽略矮
    private static let beatsGeometry = OverEarGeometry(
        band: .monobody,
        stemLength: 12, stemExtension: 0,
        cupHeight: 118, shellWidth: 37, cushionWidth: 44,
        restAngle: 24
    )

    /// AirPods Max 午夜色
    static let airPodsMaxMidnight = OverEarSpec(
        geometry: airPodsMaxGeometry,
        palette: OverEarPalette(
            archTop: Color(hex: 0x3C434F), archHigh: Color(hex: 0x454D5B),
            archMid: Color(hex: 0x2E3440), archLow: Color(hex: 0x1B2028),
            archStroke: .white.opacity(0.16),
            canopy: Color(hex: 0x282E38, alpha: 0.76), canopyMesh: Color(hex: 0xB0BCCC, alpha: 0.30),
            cupSpecular: Color(hex: 0x8591A3), cupHigh: Color(hex: 0x5A6577),
            cupMid: Color(hex: 0x37404E), cupLow: Color(hex: 0x181D26),
            cupStroke: .white.opacity(0.16), sheenOpacity: 0.36,
            cushionHigh: Color(hex: 0x6B7380), cushionMid: Color(hex: 0x4C5360), cushionLow: Color(hex: 0x2A2F38),
            crown: OverEarCrown(base: Color(hex: 0x4B5563), highlight: Color(hex: 0x9CA3AF))
        )
    )

    /// AirPods Max 银色（绯红表冠）
    static let airPodsMaxSilver = OverEarSpec(
        geometry: airPodsMaxGeometry,
        palette: OverEarPalette(
            archTop: Color(hex: 0xF3F1ED), archHigh: Color(hex: 0xF7F5F2),
            archMid: Color(hex: 0xEAE7E1), archLow: Color(hex: 0xD7D3CB),
            archStroke: .white.opacity(0.88),
            canopy: Color(hex: 0xEBE8E2, alpha: 0.72), canopyMesh: Color(hex: 0xA8A49C, alpha: 0.42),
            cupSpecular: .white, cupHigh: Color(hex: 0xE4E7EC),
            cupMid: Color(hex: 0xBCC2CC), cupLow: Color(hex: 0x7F8794),
            cupStroke: .white.opacity(0.75), sheenOpacity: 0.80,
            cushionHigh: Color(hex: 0xF3F2EF), cushionMid: Color(hex: 0xE2E1DD), cushionLow: Color(hex: 0xC2C0BA),
            crown: OverEarCrown(base: Color(hex: 0xC81E2B), highlight: Color(hex: 0xEF4444))
        )
    )

    /// Beats Studio Pro 砂岩米
    static let beatsSandstone = OverEarSpec(
        geometry: beatsGeometry,
        palette: OverEarPalette(
            archTop: Color(hex: 0xEDE7DE), archHigh: Color(hex: 0xF1ECE4),
            archMid: Color(hex: 0xDED7CC), archLow: Color(hex: 0xC5BDB1),
            archStroke: .clear,
            canopy: Color(hex: 0xF5F1EA), canopyMesh: .clear,
            cupSpecular: Color(hex: 0xF9F6F1), cupHigh: Color(hex: 0xE8E1D7),
            cupMid: Color(hex: 0xD2CABF), cupLow: Color(hex: 0xB0A79B),
            cupStroke: .white.opacity(0.75), sheenOpacity: 0.80,
            cushionHigh: Color(hex: 0xECE6DD), cushionMid: Color(hex: 0xD6CEC3), cushionLow: Color(hex: 0xB5ACA0),
            crown: nil
        )
    )

    /// Beats Studio Pro 曜石黑
    static let beatsBlack = OverEarSpec(
        geometry: beatsGeometry,
        palette: OverEarPalette(
            archTop: Color(hex: 0x30343D), archHigh: Color(hex: 0x383D47),
            archMid: Color(hex: 0x21242B), archLow: Color(hex: 0x111317),
            archStroke: .clear,
            canopy: Color(hex: 0x343842), canopyMesh: .clear,
            cupSpecular: Color(hex: 0x525866), cupHigh: Color(hex: 0x353A44),
            cupMid: Color(hex: 0x20232A), cupLow: Color(hex: 0x101216),
            cupStroke: .white.opacity(0.16), sheenOpacity: 0.36,
            cushionHigh: Color(hex: 0x3A3E48), cushionMid: Color(hex: 0x24272F), cushionLow: Color(hex: 0x13151A),
            crown: nil
        )
    )
}

// MARK: - 共用片段

private extension EarbudGeometry {
    /// 小米耳机的腔体形状（白色和黑色共用）
    static func xiaomi(earTip: EarTipStyle?) -> EarbudGeometry {
        EarbudGeometry(
            headOffset: CGPoint(x: -0.5, y: -24.0),
            headRotation: -0.46,
            headRect: CGRect(x: -22.8, y: -18.8, width: 45.6, height: 37.6),
            hasMeshVent: false,
            earTip: earTip
        )
    }
}

private extension EarTipStyle {
    static func silicone(innerHole: Color?) -> EarTipStyle {
        EarTipStyle(colors: [.white, Color(hex: 0xF1F4F8), Color(hex: 0xC3CCD9)], innerHole: innerHole)
    }
}

private extension FlankHighlight {
    static let white = FlankHighlight(leftEdge: 0.15, leftPeak: 0.92, rightPeak: 0.85, rightEdge: 0.15)
}

private extension Array where Element == Gradient.Stop {
    static let whiteBackLid: [Gradient.Stop] = [.init(color: .white, location: 0), .init(color: Color(hex: 0xEEF1F6), location: 0.35), .init(color: Color(hex: 0xCFD6E2), location: 1)]
    static let whiteBody: [Gradient.Stop] = [.init(color: Color(hex: 0xEEF1F6), location: 0), .init(color: .white, location: 0.18), .init(color: Color(hex: 0xF7F9FC), location: 0.52), .init(color: Color(hex: 0xEDF0F6), location: 0.82), .init(color: Color(hex: 0xD6DDE8), location: 1)]
    static let whiteStem: [Gradient.Stop] = [.init(color: Color(hex: 0xCFD6E2), location: 0), .init(color: .white, location: 0.46), .init(color: Color(hex: 0xC8D0DE), location: 1)]
    static let whiteHead: [Gradient.Stop] = [.init(color: .white, location: 0), .init(color: Color(hex: 0xF8FAFC), location: 0.45), .init(color: Color(hex: 0xC6CFDE), location: 1)]
}

private extension Array where Element == Color {
    static let whiteCap: [Color] = [.white, Color(hex: 0xF4F6FA), Color(hex: 0xDCE2EC)]
}

private extension Color {
    static let lightCradleWell = Color(red: 0.39, green: 0.43, blue: 0.49, opacity: 0.24)
}

extension Color {
    /// 十六进制 sRGB 颜色
    init(hex: UInt32, alpha: Double = 1.0) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: alpha
        )
    }
}
