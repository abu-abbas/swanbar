//
//  TrafficGraphView.swift
//  SwanBar
//

import SwiftUI
import Charts

/// Compact graph of the real traffic counters: download in the accent colour over a light
/// fill, upload in orange. Callers hide it until real samples exist.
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
                .interpolationMethod(.monotone)

                LineMark(
                    x: .value("Time", sample.time),
                    y: .value("Download", sample.downloadBytesPerSecond),
                    series: .value("Series", "Download")
                )
                .foregroundStyle(Color.accentColor)
                .interpolationMethod(.monotone)

                LineMark(
                    x: .value("Time", sample.time),
                    y: .value("Upload", sample.uploadBytesPerSecond),
                    series: .value("Series", "Upload")
                )
                .foregroundStyle(.orange)
                .interpolationMethod(.monotone)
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
