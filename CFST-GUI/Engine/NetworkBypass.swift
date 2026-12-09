// NetworkBypass.swift
// CFST-GUI iOS — 绕过代理直连测速（用户 2026-12-10 指定）
//
// 测速连接要测的是本机出口到候选 IP 的直连质量，不是代理出口的质量。
// 开代理时系统会把流量送进代理 / VPN 隧道，测出来的延迟和速度是代理的。
// 打开后：
// - preferNoProxies = true：忽略系统代理（Wi-Fi 代理 / PAC），
//   Apple 文档：connections should ignore proxies when they are enabled.
// - prohibitedInterfaceTypes = [.other]：不走 .other 类型接口，VPN 的 utun
//   虚拟接口属 .other，流量只走 Wi-Fi / 蜂窝物理接口，直连本机出口。
// 限制：代理若开 includeAllNetworks 全量隧道，系统可能仍强制走隧道，
// 以真机实测为准；此时关掉本开关也测不到直连，只能在代理 App 里放行。
import Foundation
import Network

enum NetworkBypass {
    static func apply(to parameters: NWParameters) {
        parameters.preferNoProxies = true
        parameters.prohibitedInterfaceTypes = [.other]
    }
}
