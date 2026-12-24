import MapKit
import PlayerCore
import SwiftUI

struct LocationSection: View {
  @ObservedObject var feed: LocationFeed
  @ObservedObject var session: RuntimeManager
  @State private var query = ""
  @State private var results: [LocationPlace] = []
  @State private var searchNote: String?
  @State private var searchID = UUID()

  private var available: Bool { session.ready && session.ownsEngine }

  var body: some View {
    Section {
      Picker(
        "Android apps see",
        selection: Binding(get: { feed.machine.choice.mode }, set: { feed.setMode($0) })
      ) {
        Text("No location").tag(LocationMode.off)
        Text("A fixed place").tag(LocationMode.fixed)
        Text("This Mac").tag(LocationMode.mac)
      }
      .pickerStyle(.segmented)
      .disabled(!available)
      if feed.machine.choice.mode == .fixed {
        placePicker.disabled(!available)
      }
      Text(status)
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    } header: {
      Text("Location")
    } footer: {
      Text(
        "A fixed place gives apps the point you pick. This Mac gives them your Mac's real position, and stops while Android is paused or stopped. Place searches go to Apple."
      )
    }
  }

  @ViewBuilder private var placePicker: some View {
    LabeledContent("Place", value: feed.machine.choice.place?.name ?? "None chosen")
    HStack {
      TextField("Search", text: $query, prompt: Text("Place or latitude, longitude"))
        .onSubmit(find)
      Button("Find", action: find)
        .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty)
    }
    ForEach(results, id: \.self) { place in
      Button(place.name) {
        feed.use(place)
        results = []
        query = ""
      }
      .buttonStyle(.link)
    }
    if let searchNote {
      Text(searchNote).font(.callout).foregroundStyle(.secondary)
    }
  }

  private var status: String {
    if session.settings.mode == .attach { return "Available with the local engine only." }
    return feed.machine.statusText
  }

  private func find() {
    let text = query.trimmingCharacters(in: .whitespaces)
    guard !text.isEmpty else { return }
    searchID = UUID()
    results = []
    searchNote = nil
    if let place = LocationPlace(coordinates: text) {
      feed.use(place)
      query = ""
      return
    }
    let request = MKLocalSearch.Request()
    request.naturalLanguageQuery = text
    let id = searchID
    searchNote = "Searching…"
    MKLocalSearch(request: request).start { response, _ in
      let found = (response?.mapItems ?? []).map { item in
        let coordinate = item.placemark.coordinate
        return LocationPlace(
          name: [item.name, item.placemark.title].compactMap { $0 }.joined(separator: ", "),
          latitude: coordinate.latitude, longitude: coordinate.longitude)
      }
      MainActor.assumeIsolated {
        guard searchID == id else { return }
        results = found
        searchNote = found.isEmpty ? "No places found. Try a latitude and longitude." : nil
      }
    }
  }
}
