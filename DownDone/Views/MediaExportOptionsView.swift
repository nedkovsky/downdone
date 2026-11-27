import SwiftUI

struct MediaExportOptionsView: View {
    let metadata: MediaMetadata
    @Binding var options: MediaDownloadOptions

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !metadata.audioLanguages.isEmpty {
                Picker(L10n.t("Audio language"), selection: $options.audioLanguage) {
                    Text(L10n.t("Default")).tag(String?.none)
                    ForEach(metadata.audioLanguages, id: \.self) { language in
                        Text(MediaLanguage.displayName(language)).tag(Optional(language))
                    }
                }
            }
            if !metadata.subtitleLanguages.isEmpty {
                Picker(L10n.t("Subtitle file"), selection: $options.subtitleLanguage) {
                    Text(L10n.t("Off")).tag(String?.none)
                    ForEach(metadata.subtitleLanguages, id: \.self) { language in
                        Text(MediaLanguage.displayName(language)).tag(Optional(language))
                    }
                }
            }
            if metadata.thumbnailURL != nil {
                Toggle(L10n.t("Save cover image"), isOn: $options.saveCover)
            }
            if options.mode == .audio && options.audioFormat == .wav {
                Picker(L10n.t("WAV sample rate"), selection: $options.wavSampleRate) {
                    ForEach(MediaSampleRate.allCases, id: \.self) { rate in
                        Text(verbatim: rate == .source ? L10n.t("Default") : "\(rate.rawValue) Hz").tag(rate)
                    }
                }
                Picker(L10n.t("WAV channels"), selection: $options.wavChannels) {
                    ForEach(MediaChannelCount.allCases, id: \.self) { channels in
                        Text(verbatim: channels == .source ? L10n.t("Default") : String(channels.rawValue)).tag(channels)
                    }
                }
            }
        }
        .pickerStyle(.menu)
        .controlSize(.small)
    }
}
