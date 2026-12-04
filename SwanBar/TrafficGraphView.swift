//
//  TrafficGraphView.swift
//  SwanBar
//

import SwiftUI
import Charts

struct TrafficGraphView: View {
    let samples: [TrafficSample]

    var body: some View {
        Chart {
            ForEach(samples) { sample in
                AreaMark(
                    x: .value("Time", sample.time),
                    y: .value("Download", sample.downloadBytesPerSecond),
                    series: .value("Series", "Download")
                )
                .foregroundStyle(Color.accentColor.opacity(0.25))
                .interpolationMethod(.catmullRom)

                LineMark(
                    x: .value("Time", sample.time),
                    y: .value("Download", sample.downloadBytesPerSecond),
                    series: .value("Series", "Download")
                )
                .foregroundStyle(Color.accentColor)
                .interpolationMethod(.catmullRom)

                LineMark(
                    x: .value("Time", sample.time),
                    y: .value("Upload", sample.uploadBytesPerSecond),
                    series: .value("Series", "Upload")
                )
                .foregroundStyle(.orange)
                .interpolationMethod(.catmullRom)
            }
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
        .chartYScale(domain: 0...yMax)
        .clipped()
    }

    /// Scales to whichever direction peaked higher, so neither line overflows the frame.
    private var yMax: Double {
        let peak = samples.map { max($0.downloadBytesPerSecond, $0.uploadBytesPerSecond) }.max() ?? 0
        return max(peak, 1) * 1.15
    }
}
