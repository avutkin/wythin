import SwiftUI

/// One input to a section: the range it is scored over, where tonight landed,
/// and what that was worth.
///
/// This replaced a paragraph. The prose said what a section was *for*, which is
/// worth saying once and does not answer the question people actually ask —
/// "why 26?" A range with a marker on it answers that without being read: the
/// eye finds the dot, the two ends say what good and bad look like in the
/// metric's own units, and the number on the right is the arithmetic.
struct SleepPartBar: View {
    @Environment(\.locale) private var appLocale
    let part: SleepScore.Part

    /// Warm at the bad end, cool at the good one, and deliberately not a
    /// traffic light. A night is not a pass or a fail, and three hard colour
    /// bands invite the reader to chase the band rather than read the value.
    private var tint: Color {
        switch part.score {
        case ..<34:  return Theme.warn
        case ..<67:  return Color(hex: "#FFC01F")
        default:     return Theme.accent
        }
    }

    var body: some View {
        let _ = appLocale
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(L10n.text(part.label))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.text)
                Spacer(minLength: 6)
                Text(SleepPresentation.text(part.display))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(tint)
                Text("\(Int(part.score.rounded()))")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .frame(width: 24, alignment: .trailing)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Theme.surface)
                        .frame(height: 5)
                    Capsule()
                        .fill(tint.opacity(0.5))
                        .frame(width: max(4, geo.size.width * part.position), height: 5)
                    // The marker, not a fill edge: the value is a point on a
                    // range, and a bar that only fills reads as a proportion of
                    // something — which is what the section score is, not this.
                    Circle()
                        .fill(tint)
                        .frame(width: 9, height: 9)
                        .overlay(Circle().strokeBorder(Theme.bg, lineWidth: 1.5))
                        .offset(x: max(0, min(geo.size.width - 9, geo.size.width * part.position - 4.5)))
                }
                .frame(height: 9)
            }
            .frame(height: 9)

            HStack {
                Text(L10n.text(part.worstLabel))
                Spacer()
                // Only worth saying when the section has more than one input.
                if part.weight < 1 {
                    Text("\(Int((part.weight * 100).rounded()))% of this section")
                        .foregroundStyle(Theme.dim.opacity(0.7))
                    Spacer()
                }
                Text(L10n.text(part.bestLabel))
            }
            .font(.system(size: 8, design: .monospaced))
            .foregroundStyle(Theme.dim.opacity(0.8))
        }
    }
}


/// Presentation of Wythin-generated stored sleep copy. The record stays in its
/// canonical source language, so switching language never rewrites a night.
enum SleepPresentation {
    static func text(_ source: String) -> String {
        let patterns: [(String, String)] = [
            (#"^([0-9]+)h ([0-9]+)m short$"#, "%@h %@m short"),
            (#"^([0-9]+)h ([0-9]+)m$"#, "%@h %@m"),
            (#"^±([0-9]+)m$"#, "±%@m"),
            (#"^([0-9]+)m outside$"#, "%@m outside"),
            (#"^([0-9]+)% of the night$"#, "%@%% of the night"),
            (#"^([0-9]+) bpm below onset$"#, "%@ bpm below onset"),
            (#"^([0-9]+)% through the night$"#, "%@%% through the night"),
            (#"^([0-9.]+) ms · ([0-9]+)% of usual$"#, "%@ ms · %@%% of usual"),
        ]
        for (pattern, key) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)) else { continue }
            let captures = (1..<match.numberOfRanges).map { index in
                let value = Range(match.range(at: index), in: source).map { String(source[$0]) } ?? ""
                if let dot = value.firstIndex(of: "."), let number = Double(value) {
                    let decimals = value.distance(from: value.index(after: dot), to: value.endIndex)
                    return String(format: "%.*f", locale: L10n.locale, decimals, number)
                }
                return value
            }
            if captures.count == 1 { return L10n.format(key, captures[0]) }
            if captures.count == 2 { return L10n.format(key, captures[0], captures[1]) }
        }
        return L10n.text(source)
    }

    static func stages(_ source: String) -> String {
        source.components(separatedBy: " · ").map { part in
            for state in ["quiet", "active", "awake"] where part.hasSuffix(" " + state) {
                let duration = String(part.dropLast(state.count + 1))
                return L10n.format("%@ %@", text(duration), L10n.text(state))
            }
            return part
        }.joined(separator: " · ")
    }

    static func arithmetic(_ source: String) -> String {
        var rendered = source
        for name in ["timing", "duration", "continuity", "autonomic"] {
            rendered = rendered.replacingOccurrences(of: name, with: L10n.text(name.capitalized).lowercased())
        }
        rendered = rendered.replacingOccurrences(of: " and ", with: " " + L10n.text("and") + " ")
        rendered = rendered.replacingOccurrences(of: "not measured — the rest are reweighted to fill it", with: L10n.text("not measured — the rest are reweighted to fill it"))
        return rendered
    }
}
