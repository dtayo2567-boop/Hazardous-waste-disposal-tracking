;; title: waste-manifest-tracker
;; version: 1.0.0
;; summary: Hazardous waste tracking system from generation to disposal
;; description: Records waste generation with composition data, logs transporter custody with GPS tracking,
;;              validates disposal at licensed facilities, and provides regulatory compliance reporting

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-invalid-manifest (err u103))
(define-constant err-already-disposed (err u104))
(define-constant err-invalid-transfer (err u105))
(define-constant err-facility-not-licensed (err u106))
(define-constant err-manifest-cancelled (err u107))
(define-constant err-invalid-status (err u108))

;; Status codes
(define-constant status-created u1)
(define-constant status-in-transit u2)
(define-constant status-at-facility u3)
(define-constant status-disposed u4)
(define-constant status-cancelled u5)

;; Data Variables
(define-data-var manifest-nonce uint u0)
(define-data-var transfer-nonce uint u0)
(define-data-var facility-nonce uint u0)

;; Data Maps

;; Store waste manifests
(define-map manifests
  { manifest-id: uint }
  {
    generator: principal,
    waste-type: (string-ascii 100),
    hazard-class: (string-ascii 50),
    composition: (string-ascii 200),
    quantity-kg: uint,
    container-count: uint,
    generation-date: uint,
    status: uint,
    current-holder: principal,
    destination-facility: (optional principal),
    disposal-method: (optional (string-ascii 100)),
    disposed-at: (optional uint),
    created-at: uint
  }
)

;; Track custody transfers
(define-map transfers
  { transfer-id: uint }
  {
    manifest-id: uint,
    from-party: principal,
    to-party: principal,
    transfer-location: (string-ascii 100),
    gps-latitude: int,
    gps-longitude: int,
    transfer-timestamp: uint,
    notes: (optional (string-ascii 200))
  }
)

;; Licensed disposal facilities
(define-map facilities
  { facility-id: uint }
  {
    operator: principal,
    facility-name: (string-ascii 100),
    license-number: (string-ascii 50),
    facility-type: (string-ascii 50),
    location: (string-ascii 100),
    licensed: bool,
    license-expiry: uint,
    total-waste-processed: uint,
    registered-at: uint
  }
)

;; Map facility operator to facility ID
(define-map operator-facility
  { operator: principal }
  { facility-id: uint }
)

;; Track manifest transfers by manifest
(define-map manifest-transfer-list
  { manifest-id: uint, transfer-index: uint }
  { transfer-id: uint }
)

;; Track transfer count per manifest
(define-map manifest-transfer-count
  { manifest-id: uint }
  { count: uint }
)

;; Generator statistics
(define-map generator-stats
  { generator: principal }
  {
    total-manifests: uint,
    total-waste-generated: uint,
    compliant-disposals: uint
  }
)

;; Transporter statistics
(define-map transporter-stats
  { transporter: principal }
  {
    total-transports: uint,
    total-waste-transported: uint
  }
)

;; Public Functions

;; Register a licensed disposal facility
(define-public (register-facility
    (facility-name (string-ascii 100))
    (license-number (string-ascii 50))
    (facility-type (string-ascii 50))
    (location (string-ascii 100))
    (license-expiry uint)
  )
  (let
    (
      (facility-id (+ (var-get facility-nonce) u1))
      (operator tx-sender)
    )
    ;; Validate inputs
    (asserts! (> license-expiry stacks-block-height) err-invalid-manifest)
    
    ;; Register facility
    (map-set facilities
      { facility-id: facility-id }
      {
        operator: operator,
        facility-name: facility-name,
        license-number: license-number,
        facility-type: facility-type,
        location: location,
        licensed: true,
        license-expiry: license-expiry,
        total-waste-processed: u0,
        registered-at: stacks-block-height
      }
    )
    
    ;; Map operator to facility
    (map-set operator-facility
      { operator: operator }
      { facility-id: facility-id }
    )
    
    ;; Increment nonce
    (var-set facility-nonce facility-id)
    
    (ok facility-id)
  )
)

;; Create waste manifest
(define-public (create-manifest
    (waste-type (string-ascii 100))
    (hazard-class (string-ascii 50))
    (composition (string-ascii 200))
    (quantity-kg uint)
    (container-count uint)
    (destination-facility-operator (optional principal))
  )
  (let
    (
      (manifest-id (+ (var-get manifest-nonce) u1))
      (generator tx-sender)
    )
    ;; Validate inputs
    (asserts! (> quantity-kg u0) err-invalid-manifest)
    (asserts! (> container-count u0) err-invalid-manifest)
    
    ;; If destination provided, verify it's a licensed facility
    (match destination-facility-operator
      dest-op
        (let
          (
            (facility-info (unwrap! (map-get? operator-facility { operator: dest-op }) err-facility-not-licensed))
            (facility (unwrap! (map-get? facilities { facility-id: (get facility-id facility-info) }) err-not-found))
          )
          (asserts! (get licensed facility) err-facility-not-licensed)
          (asserts! (> (get license-expiry facility) stacks-block-height) err-facility-not-licensed)
          true
        )
      true
    )
    
    ;; Create manifest
    (map-set manifests
      { manifest-id: manifest-id }
      {
        generator: generator,
        waste-type: waste-type,
        hazard-class: hazard-class,
        composition: composition,
        quantity-kg: quantity-kg,
        container-count: container-count,
        generation-date: stacks-block-height,
        status: status-created,
        current-holder: generator,
        destination-facility: destination-facility-operator,
        disposal-method: none,
        disposed-at: none,
        created-at: stacks-block-height
      }
    )
    
    ;; Initialize transfer count
    (map-set manifest-transfer-count
      { manifest-id: manifest-id }
      { count: u0 }
    )
    
    ;; Update generator stats
    (update-generator-stats generator quantity-kg)
    
    ;; Increment nonce
    (var-set manifest-nonce manifest-id)
    
    (ok manifest-id)
  )
)

;; Transfer custody to transporter or facility
(define-public (transfer-custody
    (manifest-id uint)
    (to-party principal)
    (transfer-location (string-ascii 100))
    (gps-latitude int)
    (gps-longitude int)
    (notes (optional (string-ascii 200)))
  )
  (let
    (
      (manifest (unwrap! (map-get? manifests { manifest-id: manifest-id }) err-not-found))
      (transfer-id (+ (var-get transfer-nonce) u1))
      (current-count (default-to { count: u0 } (map-get? manifest-transfer-count { manifest-id: manifest-id })))
      (new-count (get count current-count))
    )
    ;; Validate current holder is transferring
    (asserts! (is-eq tx-sender (get current-holder manifest)) err-unauthorized)
    
    ;; Cannot transfer if already disposed or cancelled
    (asserts! (not (is-eq (get status manifest) status-disposed)) err-already-disposed)
    (asserts! (not (is-eq (get status manifest) status-cancelled)) err-manifest-cancelled)
    
    ;; Validate GPS coordinates
    (asserts! (and (>= gps-latitude (- 90000000)) (<= gps-latitude 90000000)) err-invalid-transfer)
    (asserts! (and (>= gps-longitude (- 180000000)) (<= gps-longitude 180000000)) err-invalid-transfer)
    
    ;; Record transfer
    (map-set transfers
      { transfer-id: transfer-id }
      {
        manifest-id: manifest-id,
        from-party: tx-sender,
        to-party: to-party,
        transfer-location: transfer-location,
        gps-latitude: gps-latitude,
        gps-longitude: gps-longitude,
        transfer-timestamp: stacks-block-height,
        notes: notes
      }
    )
    
    ;; Add transfer to manifest's transfer list
    (map-set manifest-transfer-list
      { manifest-id: manifest-id, transfer-index: new-count }
      { transfer-id: transfer-id }
    )
    
    ;; Update transfer count
    (map-set manifest-transfer-count
      { manifest-id: manifest-id }
      { count: (+ new-count u1) }
    )
    
    ;; Check if to-party is a facility
    (let
      (
        (is-facility (is-some (map-get? operator-facility { operator: to-party })))
      )
      ;; Update manifest status and current holder
      (map-set manifests
        { manifest-id: manifest-id }
        (merge manifest {
          current-holder: to-party,
          status: (if is-facility status-at-facility status-in-transit)
        })
      )
    )
    
    ;; Update transporter stats
    (update-transporter-stats to-party (get quantity-kg manifest))
    
    ;; Increment transfer nonce
    (var-set transfer-nonce transfer-id)
    
    (ok transfer-id)
  )
)

;; Confirm disposal at facility
(define-public (confirm-disposal
    (manifest-id uint)
    (disposal-method (string-ascii 100))
  )
  (let
    (
      (manifest (unwrap! (map-get? manifests { manifest-id: manifest-id }) err-not-found))
      (facility-info (unwrap! (map-get? operator-facility { operator: tx-sender }) err-facility-not-licensed))
      (facility (unwrap! (map-get? facilities { facility-id: (get facility-id facility-info) }) err-not-found))
    )
    ;; Only licensed facility can confirm disposal
    (asserts! (get licensed facility) err-facility-not-licensed)
    (asserts! (> (get license-expiry facility) stacks-block-height) err-facility-not-licensed)
    
    ;; Manifest must be at facility
    (asserts! (is-eq (get status manifest) status-at-facility) err-invalid-status)
    (asserts! (is-eq tx-sender (get current-holder manifest)) err-unauthorized)
    
    ;; Update manifest
    (map-set manifests
      { manifest-id: manifest-id }
      (merge manifest {
        status: status-disposed,
        disposal-method: (some disposal-method),
        disposed-at: (some stacks-block-height)
      })
    )
    
    ;; Update facility stats
    (map-set facilities
      { facility-id: (get facility-id facility-info) }
      (merge facility {
        total-waste-processed: (+ (get total-waste-processed facility) (get quantity-kg manifest))
      })
    )
    
    ;; Update generator compliance count
    (update-generator-compliance (get generator manifest))
    
    (ok true)
  )
)

;; Cancel manifest (generator only, before disposal)
(define-public (cancel-manifest (manifest-id uint))
  (let
    (
      (manifest (unwrap! (map-get? manifests { manifest-id: manifest-id }) err-not-found))
    )
    ;; Only generator can cancel
    (asserts! (is-eq tx-sender (get generator manifest)) err-unauthorized)
    
    ;; Cannot cancel if already disposed
    (asserts! (not (is-eq (get status manifest) status-disposed)) err-already-disposed)
    
    ;; Update status
    (map-set manifests
      { manifest-id: manifest-id }
      (merge manifest { status: status-cancelled })
    )
    
    (ok true)
  )
)

;; Update facility license status (facility operator or owner)
(define-public (update-facility-license (facility-id uint) (licensed bool) (new-expiry uint))
  (let
    (
      (facility (unwrap! (map-get? facilities { facility-id: facility-id }) err-not-found))
    )
    ;; Only facility operator can update
    (asserts! (is-eq tx-sender (get operator facility)) err-unauthorized)
    
    ;; Update license
    (map-set facilities
      { facility-id: facility-id }
      (merge facility {
        licensed: licensed,
        license-expiry: new-expiry
      })
    )
    
    (ok true)
  )
)

;; Read-only Functions

;; Get manifest details
(define-read-only (get-manifest (manifest-id uint))
  (map-get? manifests { manifest-id: manifest-id })
)

;; Get transfer details
(define-read-only (get-transfer (transfer-id uint))
  (map-get? transfers { transfer-id: transfer-id })
)

;; Get facility details
(define-read-only (get-facility (facility-id uint))
  (map-get? facilities { facility-id: facility-id })
)

;; Get facility by operator
(define-read-only (get-facility-by-operator (operator principal))
  (match (map-get? operator-facility { operator: operator })
    facility-info (map-get? facilities { facility-id: (get facility-id facility-info) })
    none
  )
)

;; Get generator statistics
(define-read-only (get-generator-stats (generator principal))
  (default-to
    { total-manifests: u0, total-waste-generated: u0, compliant-disposals: u0 }
    (map-get? generator-stats { generator: generator })
  )
)

;; Get transporter statistics
(define-read-only (get-transporter-stats (transporter principal))
  (default-to
    { total-transports: u0, total-waste-transported: u0 }
    (map-get? transporter-stats { transporter: transporter })
  )
)

;; Get transfer count for manifest
(define-read-only (get-manifest-transfer-count (manifest-id uint))
  (ok (get count (default-to { count: u0 } (map-get? manifest-transfer-count { manifest-id: manifest-id }))))
)

;; Get total manifests
(define-read-only (get-manifest-count)
  (ok (var-get manifest-nonce))
)

;; Get total facilities
(define-read-only (get-facility-count)
  (ok (var-get facility-nonce))
)

;; Check if facility is licensed
(define-read-only (is-facility-licensed (operator principal))
  (match (map-get? operator-facility { operator: operator })
    facility-info
      (match (map-get? facilities { facility-id: (get facility-id facility-info) })
        facility (ok (and (get licensed facility) (> (get license-expiry facility) stacks-block-height)))
        (ok false)
      )
    (ok false)
  )
)

;; Private Functions

;; Update generator statistics
(define-private (update-generator-stats (generator principal) (quantity uint))
  (let
    (
      (current-stats (get-generator-stats generator))
    )
    (map-set generator-stats
      { generator: generator }
      (merge current-stats {
        total-manifests: (+ (get total-manifests current-stats) u1),
        total-waste-generated: (+ (get total-waste-generated current-stats) quantity)
      })
    )
  )
)

;; Update generator compliance
(define-private (update-generator-compliance (generator principal))
  (let
    (
      (current-stats (get-generator-stats generator))
    )
    (map-set generator-stats
      { generator: generator }
      (merge current-stats {
        compliant-disposals: (+ (get compliant-disposals current-stats) u1)
      })
    )
  )
)

;; Update transporter statistics
(define-private (update-transporter-stats (transporter principal) (quantity uint))
  (let
    (
      (current-stats (get-transporter-stats transporter))
    )
    (map-set transporter-stats
      { transporter: transporter }
      (merge current-stats {
        total-transports: (+ (get total-transports current-stats) u1),
        total-waste-transported: (+ (get total-waste-transported current-stats) quantity)
      })
    )
  )
)

