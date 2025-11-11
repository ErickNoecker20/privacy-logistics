;; Logistics Router Contract
;; Routing and orchestration contract for logistics interactions

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-invalid-status (err u103))
(define-constant err-already-exists (err u104))
(define-constant err-invalid-route (err u105))
(define-constant err-shipment-locked (err u106))
(define-constant err-invalid-participant (err u107))
(define-constant err-settlement-failed (err u108))

;; Status types
(define-constant status-pending u0)
(define-constant status-in-transit u1)
(define-constant status-delivered u2)
(define-constant status-cancelled u3)

;; Data Variables
(define-data-var shipment-nonce uint u0)
(define-data-var route-nonce uint u0)
(define-data-var platform-fee-percentage uint u250) ;; 2.5%
(define-data-var admin principal contract-owner)

;; Data Maps
(define-map authorized-providers principal bool)
(define-map shipments
  uint
  {
    sender: principal,
    recipient: principal,
    provider: principal,
    route-id: uint,
    status: uint,
    created-at: uint,
    delivered-at: (optional uint),
    value: uint,
    settled: bool,
    metadata: (string-utf8 256)
  }
)

(define-map routes
  uint
  {
    origin: (string-ascii 100),
    destination: (string-ascii 100),
    provider: principal,
    estimated-duration: uint,
    base-cost: uint,
    active: bool,
    capacity: uint,
    used-capacity: uint
  }
)

(define-map provider-shipments principal (list 100 uint))
(define-map sender-shipments principal (list 100 uint))
(define-map route-shipments uint (list 50 uint))
(define-map provider-ratings principal { total-rating: uint, count: uint })

;; Authorization Functions

(define-public (register-provider)
  (begin
    (map-set authorized-providers tx-sender true)
    (map-set provider-ratings tx-sender { total-rating: u0, count: u0 })
    (ok true)
  )
)

(define-public (revoke-provider (provider principal))
  (begin
    (asserts! (is-eq tx-sender (var-get admin)) err-owner-only)
    (ok (map-set authorized-providers provider false))
  )
)

(define-read-only (is-authorized-provider (provider principal))
  (default-to false (map-get? authorized-providers provider))
)

;; Route Management

(define-public (create-route
  (origin (string-ascii 100))
  (destination (string-ascii 100))
  (estimated-duration uint)
  (base-cost uint)
  (capacity uint)
)
  (let
    (
      (route-id (var-get route-nonce))
      (provider tx-sender)
    )
    (asserts! (is-authorized-provider provider) err-unauthorized)
    (asserts! (> capacity u0) err-invalid-route)
    (asserts! (> base-cost u0) err-invalid-route)
    
    (map-set routes route-id {
      origin: origin,
      destination: destination,
      provider: provider,
      estimated-duration: estimated-duration,
      base-cost: base-cost,
      active: true,
      capacity: capacity,
      used-capacity: u0
    })
    
    (var-set route-nonce (+ route-id u1))
    (ok route-id)
  )
)

(define-public (update-route-status (route-id uint) (active bool))
  (let
    (
      (route (unwrap! (map-get? routes route-id) err-not-found))
    )
    (asserts! (is-eq tx-sender (get provider route)) err-unauthorized)
    (ok (map-set routes route-id (merge route { active: active })))
  )
)

(define-public (update-route-capacity (route-id uint) (new-capacity uint))
  (let
    (
      (route (unwrap! (map-get? routes route-id) err-not-found))
    )
    (asserts! (is-eq tx-sender (get provider route)) err-unauthorized)
    (asserts! (>= new-capacity (get used-capacity route)) err-invalid-route)
    (ok (map-set routes route-id (merge route { capacity: new-capacity })))
  )
)

;; Shipment Management

(define-public (create-shipment
  (recipient principal)
  (route-id uint)
  (value uint)
  (metadata (string-utf8 256))
)
  (let
    (
      (shipment-id (var-get shipment-nonce))
      (route (unwrap! (map-get? routes route-id) err-not-found))
      (sender tx-sender)
    )
    (asserts! (get active route) err-invalid-route)
    (asserts! (< (get used-capacity route) (get capacity route)) err-invalid-route)
    
    (map-set shipments shipment-id {
      sender: sender,
      recipient: recipient,
      provider: (get provider route),
      route-id: route-id,
      status: status-pending,
      created-at: stacks-block-height,
      delivered-at: none,
      value: value,
      settled: false,
      metadata: metadata
    })
    
    (map-set routes route-id 
      (merge route { used-capacity: (+ (get used-capacity route) u1) })
    )
    
    (map-set sender-shipments sender
      (unwrap! (as-max-len?
        (append (default-to (list) (map-get? sender-shipments sender)) shipment-id)
        u100)
      err-invalid-route)
    )
    
    (map-set provider-shipments (get provider route)
      (unwrap! (as-max-len?
        (append (default-to (list) (map-get? provider-shipments (get provider route))) shipment-id)
        u100)
      err-invalid-route)
    )
    
    (map-set route-shipments route-id
      (unwrap! (as-max-len?
        (append (default-to (list) (map-get? route-shipments route-id)) shipment-id)
        u50)
      err-invalid-route)
    )
    
    (var-set shipment-nonce (+ shipment-id u1))
    (ok shipment-id)
  )
)

(define-public (update-shipment-status (shipment-id uint) (new-status uint))
  (let
    (
      (shipment (unwrap! (map-get? shipments shipment-id) err-not-found))
    )
    (asserts! (is-eq tx-sender (get provider shipment)) err-unauthorized)
    (asserts! (<= new-status status-cancelled) err-invalid-status)
    (asserts! (not (get settled shipment)) err-shipment-locked)
    
    (if (is-eq new-status status-delivered)
      (ok (map-set shipments shipment-id 
        (merge shipment { 
          status: new-status, 
          delivered-at: (some stacks-block-height) 
        })
      ))
      (ok (map-set shipments shipment-id 
        (merge shipment { status: new-status })
      ))
    )
  )
)

(define-public (settle-shipment (shipment-id uint))
  (let
    (
      (shipment (unwrap! (map-get? shipments shipment-id) err-not-found))
    )
    (asserts! (is-eq (get status shipment) status-delivered) err-invalid-status)
    (asserts! (not (get settled shipment)) err-settlement-failed)
    
    (map-set shipments shipment-id (merge shipment { settled: true }))
    (ok true)
  )
)

;; Rating System

(define-public (rate-provider (provider principal) (rating uint))
  (let
    (
      (current-rating (default-to { total-rating: u0, count: u0 } 
        (map-get? provider-ratings provider)))
    )
    (asserts! (is-authorized-provider provider) err-not-found)
    (asserts! (<= rating u5) err-invalid-status)
    (asserts! (>= rating u1) err-invalid-status)
    
    (ok (map-set provider-ratings provider {
      total-rating: (+ (get total-rating current-rating) rating),
      count: (+ (get count current-rating) u1)
    }))
  )
)

;; Query Functions

(define-read-only (get-shipment (shipment-id uint))
  (ok (map-get? shipments shipment-id))
)

(define-read-only (get-route (route-id uint))
  (ok (map-get? routes route-id))
)

(define-read-only (get-provider-shipments (provider principal))
  (ok (map-get? provider-shipments provider))
)

(define-read-only (get-sender-shipments (sender principal))
  (ok (map-get? sender-shipments sender))
)

(define-read-only (get-route-shipments (route-id uint))
  (ok (map-get? route-shipments route-id))
)

(define-read-only (get-provider-rating (provider principal))
  (ok (map-get? provider-ratings provider))
)

(define-read-only (get-shipment-count)
  (ok (var-get shipment-nonce))
)

(define-read-only (get-route-count)
  (ok (var-get route-nonce))
)

;; Admin Functions

(define-public (set-platform-fee (new-fee uint))
  (begin
    (asserts! (is-eq tx-sender (var-get admin)) err-owner-only)
    (asserts! (<= new-fee u1000) err-invalid-status) ;; Max 10%
    (ok (var-set platform-fee-percentage new-fee))
  )
)

(define-public (transfer-admin (new-admin principal))
  (begin
    (asserts! (is-eq tx-sender (var-get admin)) err-owner-only)
    (ok (var-set admin new-admin))
  )
)

(define-read-only (get-admin)
  (ok (var-get admin))
)

(define-read-only (get-platform-fee)
  (ok (var-get platform-fee-percentage))
)

