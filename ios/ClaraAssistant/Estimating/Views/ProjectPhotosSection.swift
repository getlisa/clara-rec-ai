import PhotosUI
import SwiftUI

/// Photos attached to the quote. They appear as the PROJECT PHOTOS section at the end of the
/// proposal PDF and .docx, and the agent is shown each one as it arrives.
///
/// The glasses shutter is the reason this app exists rather than the web one: a technician with
/// tools in both hands captures the equipment without touching the phone.
struct ProjectPhotosSection: View {
    let store: QuoteStore

    @State private var controller = GlassesController.shared
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var preview: QuoteImage?
    @State private var showGlassesGallery = false

    private var frozen: Bool { store.quote.isFrozen }

    var body: some View {
        Section {
            if store.images.isEmpty {
                Text("No photos yet.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(store.images) { image in
                            thumbnail(image)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            if !frozen {
                // There is deliberately no in-app shutter and no on/off switch: new photos come
                // only from the capture button on the glasses, and land here by themselves —
                // straight away when the glasses send button presses, otherwise via glasses →
                // Meta AI app → photo library once Meta transfers it.
                HStack(spacing: 10) {
                    Image(systemName: "eyeglasses")
                        .foregroundStyle(store.isAutoImportOn ? Color.accentColor : .secondary)
                    Text(statusLine)
                        .font(.subheadline)
                        .foregroundStyle(store.isAutoImportOn ? .primary : .secondary)
                    Spacer()
                    if controller.captureStatus != .idle { ProgressView() }
                }

                if case .unavailable(let reason) = controller.buttonCaptureState {
                    Label(reason, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                if let problem = store.autoImportProblem, controller.buttonCaptureState != .listening {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                // For photos taken before this estimate was open.
                Menu {
                    Button("From glasses gallery", systemImage: "photo.stack") {
                        showGlassesGallery = true
                    }
                    PhotosPicker(selection: $pickerItems, matching: .images) {
                        Label("From photo library", systemImage: "photo.on.rectangle")
                    }
                } label: {
                    Label("Add an earlier photo", systemImage: "plus")
                }
                .disabled(store.isBusy)
            }
        } header: {
            HStack {
                Text("Project photos")
                Spacer()
                if !store.images.isEmpty { Text("\(store.images.count)") }
            }
        } footer: {
            if !frozen {
                Text(controller.buttonCaptureState == .listening
                     ? "Press the capture button on your glasses as you work — each photo is added here within seconds.\n\nPhotos appear at the end of the proposal document, and the assistant sees each one to help build the estimate."
                     : "Press the button on your glasses as you work — Meta only transfers photos once the glasses are folded or in their case, and they are added here then.\n\nPhotos appear at the end of the proposal document, and the assistant sees each one to help build the estimate.")
            }
        }
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            Task {
                var jpegs: [Data] = []
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self) { jpegs.append(data) }
                }
                pickerItems = []
                await store.attachPhotos(jpegs)
            }
        }
        .sheet(isPresented: $showGlassesGallery) {
            GlassesGalleryPicker(store: store)
        }
        .sheet(item: $preview) { image in
            NavigationStack {
                AsyncImage(url: URL(string: image.url)) { rendered in
                    rendered.resizable().scaledToFit()
                } placeholder: {
                    ProgressView()
                }
                .navigationTitle(image.filename ?? "Photo")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { preview = nil }
                    }
                    if !frozen {
                        ToolbarItem(placement: .destructiveAction) {
                            Button("Delete", role: .destructive) {
                                preview = nil
                                Task { await store.removeImage(image.id) }
                            }
                        }
                    }
                }
            }
        }
    }

    private var statusLine: String {
        switch controller.buttonCaptureState {
        case .listening:
            switch controller.captureStatus {
            case .preparing: return "Capture button pressed — waking the camera…"
            case .capturing: return "Capture button pressed — taking the photo…"
            case .idle: break
            }
            let count = controller.buttonPhotoCount
            return count == 0
                ? "Ready — press the capture button on your glasses"
                : "Ready — \(count) photo\(count == 1 ? "" : "s") from the capture button"
        case .connecting:
            return "Connecting to your glasses…"
        case .waitingForGlasses:
            // Once the button has worked here the album route is off, so "fold your glasses"
            // would be a promise nothing keeps.
            if store.isButtonCaptureProven || !store.isAutoImportOn {
                return "Waiting for your glasses — put them on to use the capture button"
            }
        case .unavailable:
            if store.isButtonCaptureProven {
                return "Capture button stopped — reopen this estimate to try again"
            }
        case .off:
            break
        }
        // Meta's glasses only transfer media once they are folded or in the case, so promising
        // anything sooner sets the technician waiting for a photo that physically cannot arrive.
        if store.isAutoImportOn { return "Photos import when you fold your glasses" }
        return "Waiting for your glasses to sync"
    }

    private func thumbnail(_ image: QuoteImage) -> some View {
        Button { preview = image } label: {
            RemoteThumbnail(urlString: image.url, width: 78, height: 60)
        }
        .buttonStyle(.plain)
    }
}

/// A photo from the quote's gallery.
///
/// The URL is a time-limited S3 link, so it can legitimately fail — expired, offline, or revoked.
/// Rendering that as a permanent spinner makes a broken image look like a slow one.
struct RemoteThumbnail: View {
    let urlString: String
    var width: CGFloat = 78
    var height: CGFloat = 60

    var body: some View {
        AsyncImage(url: URL(string: urlString)) { phase in
            switch phase {
            case .success(let image):
                image.resizable().scaledToFill()
            case .failure:
                ZStack {
                    Color.secondary.opacity(0.12)
                    Image(systemName: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            case .empty:
                ZStack {
                    Color.secondary.opacity(0.12)
                    ProgressView().controlSize(.small)
                }
            @unknown default:
                Color.secondary.opacity(0.12)
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 7))
    }
}

/// The company's sales-tax rates, plus an explicit "untaxed" choice.
struct TaxRateSheet: View {
    let currentSalesTaxId: Int?
    let currentRatePercent: Double?
    let taxableSubtotal: Double?
    let onPick: (Int?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var settings: SalesTaxSettings?
    @State private var isLoading = true

    private var rates: [SalesTaxRate] { settings?.offerableRates ?? [] }

    private let companies = CompaniesAPI()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(rates) { rate in
                        Button { onPick(rate.id) } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(rate.name)
                                    Text("\(rate.ratePercent.formatted())%\(rate.source.map { " · \($0.capitalized)" } ?? "")")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if rate.id == currentSalesTaxId {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }

                    if isLoading {
                        HStack { Spacer(); ProgressView(); Spacer() }
                    } else if rates.isEmpty {
                        Text(settings?.isTaxEnabled == false
                             ? "Tax is switched off for this company."
                             : "No usable sales-tax rates configured for this company.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Rates")
                } footer: {
                    if let subtotal = taxableSubtotal {
                        Text("Applies to \(money(subtotal)) of taxable lines.")
                    }
                }

                Section {
                    // Marks the job deliberately untaxed, which the server records as a decision —
                    // so completing does not put the company default back on an exempted job.
                    Button("No tax on this estimate", role: .destructive) { onPick(nil) }
                } footer: {
                    Text("Records this estimate as deliberately untaxed.")
                }
            }
            .navigationTitle("Sales tax")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .task {
                settings = try? await companies.salesTaxSettings()
                isLoading = false
            }
        }
    }
}
