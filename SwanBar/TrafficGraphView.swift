//
//  TrafficGraphView.swift
//  SwanBar
//

import SwiftUI
import Charts

/// Compact monochrome graph of the real traffic counters: download as a solid line over a
/// light fill, upload as a dashed line. Callers hide it until real samples exist.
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
                .foregroundStyle(Color.primary.opacity(0.08))
                .interpolationMethod(.monotone)

                LineMark(
                    x: .value("Time", sample.time),
                    y: .value("Download", sample.downloadBytesPerSecond),
                    series: .value("Series", "Download")
                )
                .foregroundStyle(Color.primary.opacity(0.75))
                .lineStyle(StrokeStyle(lineWidth: 1.5))
                .interpolationMethod(.monotone)

                LineMark(
                    x: .value("Time", sample.time),
                    y: .value("Upload", sample.uploadBytesPerSecond),
                    series: .value("Series", "Upload")
                )
                .foregroundStyle(Color.secondary)
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 2]))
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
