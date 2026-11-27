import SwiftUI
import MapKit

/// UIKit-backed MKMapView picker compatible with iOS 16 through iOS 27+.
/// Supports single-tap to pick coordinates and displays both user location and target pin.
struct MapPickerView: UIViewRepresentable {
    @Binding var targetLat: Double
    @Binding var targetLon: Double
    var centerTrigger: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView(frame: .zero)
        map.showsUserLocation = true
        map.showsCompass = true
        map.showsScale = true
        map.delegate = context.coordinator

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        map.addGestureRecognizer(tap)

        let coord = CLLocationCoordinate2D(latitude: targetLat, longitude: targetLon)
        let region = MKCoordinateRegion(center: coord, latitudinalMeters: 1500, longitudinalMeters: 1500)
        map.setRegion(region, animated: false)
        context.coordinator.updatePin(on: map, coordinate: coord)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let coord = CLLocationCoordinate2D(latitude: targetLat, longitude: targetLon)
        context.coordinator.updatePin(on: map, coordinate: coord)
        if context.coordinator.lastCenterTrigger != centerTrigger {
            context.coordinator.lastCenterTrigger = centerTrigger
            let region = MKCoordinateRegion(center: coord, latitudinalMeters: 1200, longitudinalMeters: 1200)
            map.setRegion(region, animated: true)
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: MapPickerView
        var lastCenterTrigger: Int = 0
        private let pin = MKPointAnnotation()

        init(_ parent: MapPickerView) {
            self.parent = parent
            self.pin.title = "目标位置"
        }

        func updatePin(on map: MKMapView, coordinate: CLLocationCoordinate2D) {
            pin.coordinate = coordinate
            if !map.annotations.contains(where: { $0 === pin }) {
                map.addAnnotation(pin)
            }
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let map = gesture.view as? MKMapView else { return }
            let point = gesture.location(in: map)
            let coord = map.convert(point, toCoordinateFrom: map)
            parent.targetLat = coord.latitude
            parent.targetLon = coord.longitude
            updatePin(on: map, coordinate: coord)
        }
    }
}
