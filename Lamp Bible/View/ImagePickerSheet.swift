//
//  ImagePickerSheet.swift
//  Lamp Bible
//
//  Created by Claude on 2025-01-19.
//

import SwiftUI
import PhotosUI
import UIKit

/// A chosen photo on its way. It can take long to come down from iCloud, and
/// goes nowhere once the person has cancelled, closed the sheet or chosen again.
@MainActor @Observable
final class PhotoLoad {
    private(set) var isLoading = false
    @ObservationIgnored private var task: Task<Void, Never>?

    /// `finish` has the picture, or nil where there is none to show.
    func start(_ load: @escaping () async throws -> Data?, finish: @escaping (UIImage?) -> Void) {
        cancel()
        isLoading = true
        task = Task {
            var image: UIImage?
            do {
                image = try await load().flatMap(UIImage.init(data:))
                if image == nil { print("[ImagePickerSheet] No image in the chosen photo") }
            } catch {
                print("[ImagePickerSheet] Error loading image: \(error)")
            }
            guard !Task.isCancelled else { return }
            isLoading = false
            finish(image)
        }
    }

    func cancel() {
        task?.cancel()
        isLoading = false
    }
}

/// Sheet for selecting or capturing images for devotionals
struct ImagePickerSheet: View {
    @Binding var isPresented: Bool
    let onImageSelected: (UIImage) -> Void
    /// How the host is getting on with the picture, where it closes the
    /// sheet itself once the picture is in.
    var adding: Adding?
    enum Adding { case nothing, underWay, refused(UIImage) }
    @State var photo = PhotoLoad()

    @State private var showCamera = false
    @State private var showFilePicker = false
    @State private var selectedPhotoItem: PhotosPickerItem?

    var body: some View {
        NavigationStack {
            List {
                if case .refused(let image) = adding {
                    Section {
                        Button {
                            onImageSelected(image)
                        } label: {
                            Label("Add the Chosen Picture", systemImage: "photo.badge.plus")
                        }
                    } footer: {
                        Text("The writing couldn’t take the picture just now. Try again in a moment.")
                    }
                }

                Section {
                    // Use PhotosPicker directly as a view instead of modifier
                    PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                        Label("Photo Library", systemImage: "photo.on.rectangle")
                    }

                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button {
                            showCamera = true
                        } label: {
                            Label("Take Photo", systemImage: "camera")
                        }
                    }

                    Button {
                        showFilePicker = true
                    } label: {
                        Label("Import from Files", systemImage: "folder")
                    }
                }
                .disabled(isAdding)

                if photo.isLoading || isAdding {
                    Section {
                        HStack {
                            ProgressView()
                            Text(isAdding ? "Adding picture…" : "Loading image...")
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Add Image")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        photo.cancel()
                        isPresented = false
                    }
                }
            }
        }
        .onDisappear { photo.cancel() }
        .onChange(of: selectedPhotoItem) { _, newItem in
            print("[ImagePickerSheet] selectedPhotoItem changed: \(newItem != nil ? "has item" : "nil")")
            if let item = newItem {
                loadImage(from: item)
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraImagePicker { image in
                print("[ImagePickerSheet] Camera captured image: \(image.size)")
                onImageSelected(image)
                close()
            }
            .ignoresSafeArea()
        }
        .fileImporter(
            isPresented: $showFilePicker,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false
        ) { result in
            handleFileImport(result)
        }
    }

    private var isAdding: Bool {
        if case .underWay = adding { true } else { false }
    }

    private func close() {
        if adding == nil { isPresented = false }
    }

    private func loadImage(from item: PhotosPickerItem) {
        photo.start { try await item.loadTransferable(type: Data.self) } finish: { image in
            if let image {
                onImageSelected(image)
                // Small delay to ensure callback completes before dismissing
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    close()
                }
            }
            // Clear selection to allow selecting same image again
            selectedPhotoItem = nil
        }
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            print("[ImagePickerSheet] File import: \(url.lastPathComponent)")

            // Need to access security-scoped resource
            guard url.startAccessingSecurityScopedResource() else {
                print("[ImagePickerSheet] Failed to access security-scoped resource")
                return
            }
            defer { url.stopAccessingSecurityScopedResource() }

            if let data = try? Data(contentsOf: url),
               let image = UIImage(data: data) {
                print("[ImagePickerSheet] File imported successfully, size: \(image.size)")
                onImageSelected(image)
                close()
            } else {
                print("[ImagePickerSheet] Failed to load image from file")
            }

        case .failure(let error):
            print("[ImagePickerSheet] File import error: \(error.localizedDescription)")
        }
    }
}

/// UIKit wrapper for camera image capture
struct CameraImagePicker: UIViewControllerRepresentable {
    let onImageCaptured: (UIImage) -> Void

    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraImagePicker

        init(_ parent: CameraImagePicker) {
            self.parent = parent
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage {
                parent.onImageCaptured(image)
            }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }
    }
}

// MARK: - Image Alignment Picker

/// Picker for selecting image alignment in edit mode
struct ImageAlignmentPicker: View {
    @Binding var alignment: ImageAlignment

    var body: some View {
        Picker("Alignment", selection: $alignment) {
            Image(systemName: "text.alignleft")
                .tag(ImageAlignment.left)
            Image(systemName: "text.aligncenter")
                .tag(ImageAlignment.center)
            Image(systemName: "text.alignright")
                .tag(ImageAlignment.right)
            Image(systemName: "arrow.left.and.right")
                .tag(ImageAlignment.full)
        }
        .pickerStyle(.segmented)
    }
}

// MARK: - Preview

#Preview {
    ImagePickerSheet(isPresented: .constant(true)) { _ in }
}
