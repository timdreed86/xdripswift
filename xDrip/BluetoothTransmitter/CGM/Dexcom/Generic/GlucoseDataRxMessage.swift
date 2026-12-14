import Foundation

struct GlucoseDataRxMessage {
    
    let transmitterStatus: UInt8
    
    let calculatedValue: Double
    
    let algorithmStatus: DexcomAlgorithmState

    /// Tim 2026-12-14: use the G6 transmitter's own trend arrow
    /// - trend rate in mg/dL per minute from byte 13 (same layout as the G6 message), nil when unknown
    let trendRate: Double?

    init?(data: Data) {

        guard data.count >= 14 else { return nil }
        
        guard data.starts(with: .glucoseRx) else { return nil }
        
        transmitterStatus = data[1]
        
        calculatedValue = Double(Data(data[10..<12]).to(UInt16.self) & 0xfff)
        
        if let receivedState = DexcomAlgorithmState(rawValue: data[12]) {
            
            algorithmStatus = receivedState
            
        } else {
            
            algorithmStatus = DexcomAlgorithmState.None
            
        }
        
        trendRate = DexcomTransmitterTrend.rate(fromTrendByte: data[13])
        
    }

}
