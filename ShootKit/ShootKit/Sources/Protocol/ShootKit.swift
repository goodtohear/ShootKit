//
//  ShootKitProtocol.swift
//  ShootKit
//
//  Created by Michael Forrest on 02/06/2023.
//

import Foundation
import Network

struct ShootKit{
    /// `peerToPeer`: Video Pencil's video, which goes over the direct Wi-Fi link to the iPad
    /// (AWDL, as Sidecar uses) when it's offered. Through the router the iPad got 1 to 24 frames
    /// a second with gaps of up to 1.8 s; over the direct link, 30 a second with gaps of about
    /// 50 ms. The direct link is IPv6 only, so it isn't held to IPv4 as Shoot's camera is
    static func applicationServiceParameters(peerToPeer: Bool = false) -> NWParameters {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 2
        if peerToPeer {
            // Each frame's last piece goes at once, not held for the ack of the one before
            // (Nagle, against the iPad's delayed acks): it halved the iPad's longest gaps
            tcpOptions.noDelay = true
        }

        let parameters = NWParameters(tls: nil, tcp: tcpOptions)

        parameters.multipathServiceType = .disabled
        parameters.serviceClass = .interactiveVideo
        parameters.allowLocalEndpointReuse = false // true
        parameters.allowFastOpen = true

        let videoOptions = NWProtocolFramer.Options(definition: VideoProtocol.definition)
        parameters.defaultProtocolStack.applicationProtocols.insert(videoOptions, at: 0)

        if peerToPeer {
            parameters.includePeerToPeer = true
        } else {
            (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        }
        return parameters
    }

    static func nwBrowser(for type: BonjourServiceName)->NWBrowser{
        NWBrowser(for: .bonjour(type: type.rawValue, domain: nil), using: applicationServiceParameters(peerToPeer: type == .videoPencilApp))
    }

    /// The direct Wi-Fi link (AWDL) a browse result is offered over, if it is
    static func directLink(of result: NWBrowser.Result) -> NWInterface? {
        result.interfaces.first { $0.name.hasPrefix("awdl") }
    }
    
    enum BonjourServiceName: String{
        case shootReceiver = "_shoot_receiver._tcp"
        case videoPencilApp = "_videopencil_ios._tcp"
    }

}

extension NWListener.Service{
    init(type: ShootKit.BonjourServiceName){
        self.init(type: type.rawValue)
    }
}
