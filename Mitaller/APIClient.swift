//
//  APIClient.swift
//  Mitaller
//

import Foundation

enum APIClientError: LocalizedError {
    case invalidURL
    case invalidResponse
    case server(Int, String?)

    var errorDescription: String? {
        switch self {
        case .invalidURL: "URL de API no valida"
        case .invalidResponse: "Respuesta de API no valida"
        case .server(let status, let message):
            if let message, !message.isEmpty {
                "Error de servidor \(status): \(message)"
            } else {
                "Error de servidor \(status)"
            }
        }
    }
}

struct APISnapshot {
    let orders: [WorkshopOrder]
    let tasks: [WorkshopTask]
    let stock: [StockRow]
    let purchaseNeeds: [PurchaseNeed]
    let purchaseMatrix: [PurchaseMatrixGroup]
    let dtfPrintJobs: [DtfPrintJob]
}

struct ArchiveRetroOrdersResponse: Decodable {
    let archived: Int
    let orders: [ArchivedRetroOrder]
}

struct ArchivedRetroOrder: Decodable, Identifiable {
    let id: String
    let orderNumber: String
}

struct APIClient {
    var baseURL: URL
    var token: String? = nil
    /// Shared secret for the internal mobile routes. Must match MOBILE_API_KEY on the API.
    var mobileApiKey: String? = Bundle.main.object(forInfoDictionaryKey: "MOBILE_API_KEY") as? String

    static let shared: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 8
        config.requestCachePolicy = .useProtocolCachePolicy
        config.urlCache = URLCache(memoryCapacity: 32 * 1024 * 1024, diskCapacity: 256 * 1024 * 1024, diskPath: "mitaller-http")
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 90
        return URLSession(configuration: config)
    }()

    func fetchSnapshot() async throws -> APISnapshot {
        async let orders: [OrderDTO] = get("/orders")
        async let tasks: [TaskDTO] = get("/production/tasks/priority-queue")
        async let stock: [StockDTO] = get("/stock")
        async let purchaseNeeds: [PurchaseNeedDTO] = get("/purchase-needs/today")
        async let purchaseMatrix: PurchaseMatrixDTO = get("/purchase-needs/matrix")
        async let dtfPrintJobs: [DtfPrintJobDTO] = get("/dtf-print/jobs")

        return try await APISnapshot(
            orders: orders.map(\.workshopOrder),
            tasks: tasks.map(\.workshopTask),
            stock: stock.flatMap(\.stockRows),
            purchaseNeeds: purchaseNeeds.map(\.purchaseNeed),
            purchaseMatrix: purchaseMatrix.groups.map(\.purchaseMatrixGroup),
            dtfPrintJobs: dtfPrintJobs.map(\.dtfPrintJob)
        )
    }

    func importShopifyOrders() async throws {
        let request = try jsonRequest(path: "/orders/import-shopify", method: "POST", body: EmptyBody())
        let _: EmptyResponse = try await perform(request)
    }

    func archiveRetroPreorderOrders() async throws -> ArchiveRetroOrdersResponse {
        let request = try jsonRequest(path: "/orders/archive-retro-preorder", method: "POST", body: EmptyBody())
        return try await perform(request)
    }

    func startTask(id: String) async throws {
        try await patchTask(path: "/production/tasks/\(id)/start")
    }

    func completeTask(id: String) async throws {
        try await patchTask(path: "/production/tasks/\(id)/complete")
    }

    func blockTask(id: String, reason: String) async throws {
        let request = try jsonRequest(path: "/production/tasks/\(id)/block", method: "PATCH", body: BlockRequest(reason: reason))
        let _: EmptyResponse = try await perform(request)
    }

    func markOrderPrepared(id: String, photo: Data? = nil) async throws -> WorkshopOrder {
        let request = try jsonRequest(
            path: "/orders/\(Self.pathSegment(id))/mark-prepared",
            method: "PATCH",
            body: MarkPreparedRequest(photoBase64: photo?.base64EncodedString())
        )
        let response: OrderDTO = try await perform(request)
        return response.workshopOrder
    }

    func confirmOrderPicking(id: String) async throws -> WorkshopOrder {
        let request = try jsonRequest(path: "/orders/\(Self.pathSegment(id))/confirm-picking", method: "PATCH", body: EmptyBody())
        let response: OrderDTO = try await perform(request)
        return response.workshopOrder
    }

    func markDamagedGarment(orderId: String, stockItemId: String, quantity: Int = 1, reason: String? = nil) async throws {
        let request = try jsonRequest(
            path: "/orders/\(Self.pathSegment(orderId))/damaged-garment",
            method: "PATCH",
            body: DamagedGarmentRequest(stockItemId: stockItemId, quantity: quantity, reason: reason)
        )
        let _: EmptyResponse = try await perform(request)
    }

    func orderPackagePhotoURL(orderId: String) -> URL? {
        URL(string: "/orders/\(Self.pathSegment(orderId))/package-photo", relativeTo: baseURL)?.absoluteURL
    }

    func reopenOrderPreparation(id: String) async throws -> WorkshopOrder {
        let request = try jsonRequest(path: "/orders/\(id)/reopen-preparation", method: "PATCH", body: EmptyBody())
        let response: OrderDTO = try await perform(request)
        return response.workshopOrder
    }

    func createLabel(orderId: String) async throws -> ShipmentDTO {
        let request = try jsonRequest(path: "/shipments/\(Self.pathSegment(orderId))/create-label", method: "POST", body: EmptyBody())
        return try await perform(request)
    }

    func scanLabel(orderId: String, barcode: String, photo: Data? = nil) async throws -> ShipmentDTO {
        let request = try jsonRequest(
            path: "/shipments/\(Self.pathSegment(orderId))/scan-label",
            method: "POST",
            body: ScanLabelRequest(barcode: barcode, photoBase64: photo?.base64EncodedString())
        )
        return try await perform(request)
    }

    func finalizeWithoutLabel(orderId: String) async throws -> ShipmentDTO {
        let request = try jsonRequest(path: "/shipments/\(Self.pathSegment(orderId))/finalize-without-label", method: "POST", body: EmptyBody())
        return try await perform(request)
    }

    func finalizeCreatedLabel(orderId: String) async throws -> ShipmentDTO {
        let request = try jsonRequest(path: "/shipments/\(Self.pathSegment(orderId))/finalize-created-label", method: "POST", body: EmptyBody())
        return try await perform(request)
    }

    func finalizedShipments() async throws -> [FinalizedShipment] {
        try await get("/shipments/finalized")
    }

    func finalizedDailySummary(days: Int = 60) async throws -> FinalizedDailySummary {
        try await get("/shipments/finalized/daily?days=\(days)")
    }

    func reprintLabel(shipmentId: String) async throws {
        let request = try jsonRequest(path: "/shipments/\(Self.pathSegment(shipmentId))/reprint", method: "POST", body: EmptyBody())
        let _: EmptyResponse = try await perform(request)
    }

    func reprintLabelByOrder(orderId: String) async throws {
        let request = try jsonRequest(path: "/shipments/order/\(Self.pathSegment(orderId))/reprint", method: "POST", body: EmptyBody())
        let _: EmptyResponse = try await perform(request)
    }

    func shipmentTracking(_ id: String) async throws -> ShipmentTrackingResponse {
        try await get("/shipments/\(Self.pathSegment(id))/tracking")
    }

    func packagePhotoURL(shipmentId: String) -> URL? {
        URL(string: "/shipments/\(Self.pathSegment(shipmentId))/package-photo", relativeTo: baseURL)?.absoluteURL
    }

    func setStockQuantity(sku: String, quantity: Int) async throws {
        let request = try jsonRequest(path: "/stock/\(Self.pathSegment(sku))/quantity", method: "PATCH", body: SetStockQuantityRequest(quantity: quantity))
        let _: StockDTO = try await perform(request)
    }

    func createStockItem(_ body: CreateStockItemRequest) async throws {
        let request = try jsonRequest(path: "/stock/items", method: "POST", body: body)
        let _: StockDTO = try await perform(request)
    }

    func updateStockItem(sku: String, minStock: Int) async throws {
        let request = try jsonRequest(path: "/stock/\(Self.pathSegment(sku))", method: "PATCH", body: UpdateStockItemRequest(minStock: minStock))
        let _: StockDTO = try await perform(request)
    }

    func approveCrewCollaboration(_ collabId: String) async throws -> CrewApproveResult {
        let request = try jsonRequest(path: "/crew/collaborations/\(Self.pathSegment(collabId))/approve", method: "POST", body: EmptyBody())
        return try await perform(request)
    }

    func crewPerformance(_ collabId: String) async throws -> CrewPerformance {
        try await get("/crew/collaborations/\(Self.pathSegment(collabId))/performance")
    }

    // MARK: - Estantería cambios/devs
    func shelfCatalog() async throws -> [ShelfCatalogProduct] { try await get("/shelf/catalog") }
    func shelfItems() async throws -> [ShelfItem] { try await get("/shelf") }
    func shelfFulfillable() async throws -> ShelfFulfillable { try await get("/shelf/fulfillable") }
    func addShelfItem(_ body: CreateShelfItemRequest) async throws -> ShelfItem {
        let request = try jsonRequest(path: "/shelf", method: "POST", body: body)
        return try await perform(request)
    }
    func createUniqueShelfProduct(_ body: CreateShelfUniqueProductRequest) async throws -> ShelfUniqueProductResponse {
        let request = try jsonRequest(path: "/shelf/unique-product", method: "POST", body: body)
        return try await perform(request)
    }
    func requestShelfBarcodePrint() async throws -> ShelfBarcodePrintRequestResponse {
        let request = try jsonRequest(path: "/shelf/barcodes/request-print", method: "POST", body: EmptyBody())
        return try await perform(request)
    }
    func adjustShelfItem(_ id: String, quantity: Int) async throws {
        let request = try jsonRequest(path: "/shelf/\(Self.pathSegment(id))", method: "PATCH", body: ShelfQtyRequest(quantity: quantity))
        let _: EmptyResponse = try await perform(request)
    }
    func deleteShelfItem(_ id: String) async throws {
        var request = try self.request(path: "/shelf/\(Self.pathSegment(id))", method: "DELETE")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let _: EmptyResponse = try await perform(request)
    }

    // MARK: - Carrier returns (envíos devueltos)
    func carrierReturns(status: String? = nil) async throws -> [CarrierReturn] {
        if let status { return try await get("/carrier-returns?status=\(Self.pathSegment(status))") }
        return try await get("/carrier-returns")
    }
    func createCarrierReturn(orderNumber: String, reason: String, notes: String?) async throws -> CarrierReturn {
        let request = try jsonRequest(path: "/carrier-returns", method: "POST", body: CreateCarrierReturnRequest(orderNumber: orderNumber, reason: reason, notes: notes))
        return try await perform(request)
    }
    func updateCarrierReturn(_ id: String, body: UpdateCarrierReturnRequest) async throws -> CarrierReturn {
        let request = try jsonRequest(path: "/carrier-returns/\(Self.pathSegment(id))", method: "PATCH", body: body)
        return try await perform(request)
    }
    func carrierReturnByTracking(tracking: String, reason: String) async throws -> CarrierDetectResult {
        let request = try jsonRequest(path: "/carrier-returns/by-tracking", method: "POST", body: CarrierByTrackingRequest(tracking: tracking, reason: reason))
        return try await perform(request)
    }
    func requestCarrierReturnPayment(_ id: String) async throws -> CarrierReturn {
        let request = try jsonRequest(path: "/carrier-returns/\(Self.pathSegment(id))/request-payment", method: "POST", body: EmptyBody())
        return try await perform(request)
    }

    func deleteInfluencer(_ id: String) async throws {
        var request = try self.request(path: "/influencers/\(Self.pathSegment(id))", method: "DELETE")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let _: EmptyResponse = try await perform(request)
    }

    func mappingWorkbench() async throws -> MappingWorkbench {
        try await get("/purchase-needs/mapping-workbench")
    }

    func saveProductMapping(_ mapping: ProductMappingSaveRequest) async throws -> ProductMapping {
        let request = try jsonRequest(path: "/purchase-needs/product-mappings", method: "POST", body: mapping)
        return try await perform(request)
    }

    func orderPickingList(orderId: String) async throws -> OrderPickingList {
        try await get("/purchase-needs/order/\(Self.pathSegment(orderId))/picking-list")
    }

    func fulfillableOrders() async throws -> FulfillableOrdersResponse {
        try await get("/purchase-needs/fulfillable")
    }

    func supplierPurchaseOrders() async throws -> [SupplierPurchaseOrder] {
        try await get("/supplier/purchase-orders")
    }

    func extraPurchaseCatalog() async throws -> ExtraPurchaseCatalog {
        try await get("/supplier/extra-purchase/catalog")
    }

    func generateExtraSupplierPurchaseOrder(lines: [ExtraPurchaseLineRequest], comment: String?) async throws -> SupplierPurchaseOrderActionResponse {
        let request = try jsonRequest(
            path: "/supplier/purchase-orders/extra",
            method: "POST",
            body: ExtraPurchaseOrderRequest(lines: lines, comment: comment)
        )
        return try await perform(request)
    }

    func generateDailySupplierPurchaseOrder(submit: Bool = false, purchaseMode: SupplierPurchaseMode = .safetyStock) async throws -> SupplierPurchaseOrderActionResponse {
        let request = try jsonRequest(
            path: "/supplier/purchase-orders/daily",
            method: "POST",
            body: SupplierPurchaseOrderGenerateRequest(submit: submit, purchaseMode: purchaseMode.rawValue)
        )
        return try await perform(request)
    }

    func planHalfPurchase(id: String) async throws -> SupplierPurchaseBudget {
        let request = try request(path: "/supplier/purchase-orders/\(Self.pathSegment(id))/half", method: "POST")
        return try await perform(request)
    }

    func planPurchaseBudget(id: String, cents: Int) async throws -> SupplierPurchaseBudget {
        let request = try jsonRequest(
            path: "/supplier/purchase-orders/\(Self.pathSegment(id))/budget",
            method: "POST", body: ["budgetCents": cents]
        )
        return try await perform(request)
    }

    func preparePartialPurchase(id: String, quantities: [String: Int]) async throws -> SupplierPurchaseOrderActionResponse {
        let request = try jsonRequest(
            path: "/supplier/purchase-orders/\(Self.pathSegment(id))/partial",
            method: "POST",
            body: ["quantities": quantities]
        )
        return try await perform(request)
    }

    func submitSupplierPurchaseOrder(id: String) async throws -> SupplierPurchaseOrderActionResponse {
        let request = try jsonRequest(path: "/supplier/purchase-orders/\(Self.pathSegment(id))/submit", method: "POST", body: EmptyBody())
        return try await perform(request)
    }

    func scanStockReceipt(rawText: String, photo: Data? = nil) async throws -> StockReceipt {
        let request = try jsonRequest(
            path: "/stock/receipts/scan",
            method: "POST",
            body: ScanStockReceiptRequest(rawText: rawText, photoBase64: photo?.base64EncodedString(), supplier: nil)
        )
        return try await perform(request)
    }

    func confirmStockReceipt(id: String, lines: [StockReceiptConfirmLine]) async throws -> StockReceipt {
        let request = try jsonRequest(path: "/stock/receipts/\(Self.pathSegment(id))/confirm", method: "POST", body: ConfirmStockReceiptRequest(lines: lines))
        return try await perform(request)
    }

    func uploadManualLabel(filename: String, pdfData: Data) async throws -> ManualPrintResponse {
        let request = try jsonRequest(
            path: "/manual-print",
            method: "POST",
            body: ManualPrintRequest(filename: filename, pdfBase64: pdfData.base64EncodedString())
        )
        return try await perform(request)
    }

    func dtfPrintJobs() async throws -> [DtfPrintJob] {
        let rows: [DtfPrintJobDTO] = try await get("/dtf-print/jobs")
        return rows.map(\.dtfPrintJob)
    }

    func generateDtfPrintJobs() async throws -> DtfPrintGenerateResult {
        let request = try jsonRequest(path: "/dtf-print/jobs/generate", method: "POST", body: EmptyBody())
        let response: DtfPrintGenerateResultDTO = try await perform(request)
        return response.dtfPrintGenerateResult
    }

    func economicsToday() async throws -> EconomicsSummary { try await get("/economics/today") }
    func economicsMonth() async throws -> EconomicsSummary { try await get("/economics/month") }
    func economicsRange(from: Date, to: Date) async throws -> EconomicsSummary {
        let formatter = DateFormatter.apiDay
        return try await get("/economics/range?from=\(formatter.string(from: from))&to=\(formatter.string(from: to))")
    }
    func economicsProducts() async throws -> [ProductMarginRow] { try await get("/economics/products") }
    func economicsGrowthControl() async throws -> GrowthControlSummary { try await get("/economics/growth-control") }
    func salesCashflow() async throws -> SalesCashflowSummary { try await get("/economics/sales-cashflow") }
    func extremeSavingsPlan() async throws -> ExtremeSavingsSummary { try await get("/economics/extreme-savings") }
    func addExtremeSavingsContribution(amount: Double, notes: String? = nil) async throws {
        let request = try jsonRequest(
            path: "/economics/extreme-savings/contributions",
            method: "POST",
            body: ExtremeSavingsContributionRequest(amount: amount, notes: notes)
        )
        let _: EmptyResponse = try await perform(request)
    }
    func deleteExtremeSavingsContribution(id: String) async throws {
        var request = try self.request(path: "/economics/extreme-savings/contributions/\(Self.pathSegment(id))", method: "DELETE")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let _: EmptyResponse = try await perform(request)
    }
    func payExtremeSavingsLiability(id: String, amount: Double) async throws {
        let request = try jsonRequest(
            path: "/economics/extreme-savings/liabilities/\(Self.pathSegment(id))/pay",
            method: "POST",
            body: ExtremeSavingsLiabilityPaymentRequest(amount: amount)
        )
        let _: EmptyResponse = try await perform(request)
    }
    func economicsPayouts() async throws -> ShopifyPayoutsSummary { try await get("/economics/payouts") }
    func economicsForOrder(_ id: String) async throws -> OrderBreakdown {
        try await get("/economics/order/\(Self.pathSegment(id))")
    }

    func employees() async throws -> [EmployeeRecord] { try await get("/employees") }
    func employeeSummary(from: Date? = nil, to: Date? = nil) async throws -> EmployeeSummary {
        let formatter = DateFormatter.apiDay
        if let from, let to {
            return try await get("/employees/summary?from=\(formatter.string(from: from))&to=\(formatter.string(from: to))")
        }
        return try await get("/employees/summary")
    }
    func createEmployee(_ body: EmployeeSaveRequest) async throws -> EmployeeRecord {
        let request = try jsonRequest(path: "/employees", method: "POST", body: body)
        return try await perform(request)
    }
    func updateEmployee(id: String, body: EmployeeSaveRequest) async throws -> EmployeeRecord {
        let request = try jsonRequest(path: "/employees/\(Self.pathSegment(id))", method: "PATCH", body: body)
        return try await perform(request)
    }
    func clockInEmployee(id: String) async throws -> EmployeeShift {
        let request = try jsonRequest(path: "/employees/\(Self.pathSegment(id))/clock-in", method: "POST", body: EmptyBody())
        return try await perform(request)
    }
    func clockOutEmployee(id: String, breakMinutes: Int = 0) async throws -> EmployeeShift {
        let request = try jsonRequest(path: "/employees/\(Self.pathSegment(id))/clock-out", method: "POST", body: EmployeeClockOutRequest(breakMinutes: breakMinutes))
        return try await perform(request)
    }
    func setEmployeeManualHours(id: String, date: Date, hours: Double, notes: String? = nil) async throws -> EmployeeShift {
        let formatter = DateFormatter.apiDay
        let request = try jsonRequest(
            path: "/employees/\(Self.pathSegment(id))/manual-hours",
            method: "POST",
            body: EmployeeManualHoursRequest(date: formatter.string(from: date), hours: hours, notes: notes)
        )
        return try await perform(request)
    }
    func assignOrderToEmployee(employeeId: String, orderNumber: String, role: String = "PREPARACION", units: Int = 1, minutesSpent: Int = 0) async throws -> EmployeeOrderContribution {
        let request = try jsonRequest(
            path: "/employees/\(Self.pathSegment(employeeId))/orders",
            method: "POST",
            body: EmployeeAssignOrderRequest(orderNumber: orderNumber, role: role, units: units, minutesSpent: minutesSpent)
        )
        return try await perform(request)
    }
    func startEmployeeWorkSession(employeeId: String, orderIds: [String], role: String = "PREPARACION") async throws -> EmployeeWorkSession {
        let request = try jsonRequest(
            path: "/employees/\(Self.pathSegment(employeeId))/work-sessions",
            method: "POST",
            body: EmployeeStartWorkSessionRequest(orderIds: orderIds, role: role)
        )
        return try await perform(request)
    }
    func finishEmployeeWorkSession(employeeId: String, sessionId: String) async throws -> EmployeeWorkSessionFinishResult {
        let request = try jsonRequest(
            path: "/employees/\(Self.pathSegment(employeeId))/work-sessions/\(Self.pathSegment(sessionId))/finish",
            method: "POST",
            body: EmptyBody()
        )
        return try await perform(request)
    }

    func bankStatus() async throws -> BankStatus {
        try await get("/bank/status")
    }

    func bankInstitutions(country: String = "ES") async throws -> [BankInstitution] {
        try await get("/bank/institutions?country=\(country)")
    }

    func bankConnect(institutionId: String, institutionName: String?) async throws -> BankConnection {
        let request = try jsonRequest(
            path: "/bank/connect",
            method: "POST",
            body: BankConnectRequest(institutionId: institutionId, institutionName: institutionName, redirectUrl: nil)
        )
        return try await perform(request)
    }

    func bankSync(from: Date? = nil, to: Date? = nil) async throws -> BankSyncResponse {
        let formatter = DateFormatter.apiDay
        let request = try jsonRequest(
            path: "/bank/sync",
            method: "POST",
            body: BankSyncRequest(from: from.map { formatter.string(from: $0) }, to: to.map { formatter.string(from: $0) })
        )
        return try await perform(request)
    }

    func bankAccounts() async throws -> BankAccountsSummary { try await get("/bank/accounts") }
    func bankAdviseExpense(amount: Double, concept: String) async throws -> BankExpenseAdvice {
        let request = try jsonRequest(
            path: "/bank/advisor/expense",
            method: "POST",
            body: BankExpenseAdviceRequest(amount: amount, concept: concept.isEmpty ? nil : concept)
        )
        return try await perform(request)
    }
    func bankAllocation() async throws -> AllocationPlan { try await get("/bank/allocation") }
    func cashflow() async throws -> CashflowSummary { try await get("/economics/cashflow") }
    func retroAstonPlan() async throws -> RetroAstonPlan {
        try await get("/economics/preorders/retro-aston")
    }
    func markRetroAstonPayment(milestone: Int, amount: Double? = nil) async throws {
        let request = try jsonRequest(
            path: "/economics/preorders/retro-aston/milestones/\(milestone)/pay",
            method: "POST",
            body: PreorderPaymentRequest(amount: amount)
        )
        let _: EmptyResponse = try await perform(request)
    }
    func unmarkRetroAstonPayment(milestone: Int) async throws {
        var request = try self.request(path: "/economics/preorders/retro-aston/milestones/\(milestone)/pay", method: "DELETE")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let _: EmptyResponse = try await perform(request)
    }
    func fixedExpenses(period: String? = nil) async throws -> FixedExpenseSummary {
        if let period { return try await get("/economics/fixed-expenses?period=\(Self.queryValue(period))") }
        return try await get("/economics/fixed-expenses")
    }
    func createFixedExpense(_ body: FixedExpenseSaveRequest) async throws -> FixedExpenseItem {
        let request = try jsonRequest(path: "/economics/fixed-expenses", method: "POST", body: body)
        return try await perform(request)
    }
    func updateFixedExpense(id: String, body: FixedExpenseSaveRequest) async throws -> FixedExpenseItem {
        let request = try jsonRequest(path: "/economics/fixed-expenses/\(Self.pathSegment(id))", method: "PATCH", body: body)
        return try await perform(request)
    }
    func deleteFixedExpense(id: String) async throws {
        var request = try self.request(path: "/economics/fixed-expenses/\(Self.pathSegment(id))", method: "DELETE")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let _: EmptyResponse = try await perform(request)
    }
    func markFixedExpensePaid(id: String, period: String? = nil, amount: Double? = nil) async throws {
        let request = try jsonRequest(path: "/economics/fixed-expenses/\(Self.pathSegment(id))/pay", method: "POST", body: FixedExpensePayRequest(period: period, amount: amount))
        let _: EmptyResponse = try await perform(request)
    }
    func unmarkFixedExpensePaid(id: String, period: String? = nil) async throws {
        let suffix = period.map { "?period=\(Self.queryValue($0))" } ?? ""
        var request = try self.request(path: "/economics/fixed-expenses/\(Self.pathSegment(id))/pay\(suffix)", method: "DELETE")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let _: EmptyResponse = try await perform(request)
    }
    func markPayout(_ id: String) async throws {
        let request = try jsonRequest(path: "/economics/cashflow/\(Self.pathSegment(id))/mark", method: "POST", body: EmptyBody())
        let _: EmptyResponse = try await perform(request)
    }
    func unmarkPayout(_ id: String) async throws {
        var request = try self.request(path: "/economics/cashflow/\(Self.pathSegment(id))/mark", method: "DELETE")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let _: EmptyResponse = try await perform(request)
    }

    func listReturns() async throws -> [ReturnRecord] { try await get("/mobile-returns") }

    func returnByTracking(_ tracking: String) async throws -> ReturnRecord {
        try await get("/mobile-returns/by-tracking/\(Self.pathSegment(tracking))")
    }

    func markReturnReceived(_ id: String) async throws -> ReturnRecord {
        let request = try jsonRequest(path: "/mobile-returns/\(Self.pathSegment(id))/received", method: "POST", body: EmptyBody())
        return try await perform(request)
    }

    func verifyReturn(_ id: String, status: String, notes: String?) async throws -> ReturnRecord {
        let request = try jsonRequest(path: "/mobile-returns/\(Self.pathSegment(id))/verify", method: "POST", body: VerifyReturnRequest(verificationStatus: status, verificationNotes: notes))
        return try await perform(request)
    }

    // MARK: - Meta Ads
    func metaSummary(from: Date, to: Date) async throws -> MetaSummary {
        let f = DateFormatter.apiDay
        return try await get("/meta/summary?from=\(f.string(from: from))&to=\(f.string(from: to))")
    }
    func metaDailySpend(date: Date) async throws -> MetaDailySpend {
        let f = DateFormatter.apiDay
        return try await get("/meta/spend/daily?date=\(f.string(from: date))")
    }
    func metaBilling() async throws -> MetaBillingStatus {
        try await get("/meta/billing")
    }
    func metaCampaignDetail(id: String, from: Date, to: Date) async throws -> MetaCampaignDetail {
        let f = DateFormatter.apiDay
        return try await get("/meta/campaigns/\(Self.pathSegment(id))?from=\(f.string(from: from))&to=\(f.string(from: to))")
    }
    func metaTemplates() async throws -> [MetaTemplate] { try await get("/meta/templates") }
    func metaCreateCampaign(_ body: MetaCreateCampaignRequest) async throws -> MetaCreateCampaignResult {
        let request = try jsonRequest(path: "/meta/campaigns", method: "POST", body: body)
        return try await perform(request)
    }
    func metaAutopilot() async throws -> MetaAutopilot { try await get("/meta/autopilot") }
    func setAutopilotMode(_ mode: String) async throws -> MetaAutopilotModeResult {
        let request = try jsonRequest(path: "/meta/autopilot/mode", method: "POST", body: MetaAutopilotModeRequest(mode: mode))
        return try await perform(request)
    }
    func metaPauseWeak() async throws -> MetaPauseWeakResult {
        let request = try jsonRequest(path: "/meta/autopilot/pause-weak", method: "POST", body: EmptyBody())
        return try await perform(request)
    }

    func metaSetCampaignStatus(_ id: String, status: String) async throws {
        let request = try jsonRequest(path: "/meta/campaigns/\(Self.pathSegment(id))/status", method: "POST", body: MetaStatusRequest(status: status))
        let _: EmptyResponse = try await perform(request)
    }
    func adsHealth(from: Date? = nil, to: Date? = nil) async throws -> AdsHealth {
        let f = DateFormatter.apiDay
        if let from, let to { return try await get("/economics/ads-health?from=\(f.string(from: from))&to=\(f.string(from: to))") }
        return try await get("/economics/ads-health")
    }
    func metaApplyRecommendation(_ body: MetaApplyRecommendationRequest) async throws -> MetaApplyRecommendationResult {
        let request = try jsonRequest(path: "/meta/recommendations/apply", method: "POST", body: body)
        return try await perform(request)
    }
    func metaPreviewRecommendation(_ body: MetaApplyRecommendationRequest) async throws -> MetaRecommendationPreview {
        let request = try jsonRequest(path: "/meta/recommendations/preview", method: "POST", body: body)
        return try await perform(request)
    }
    func metaRecommendationHistory(limit: Int = 30) async throws -> [MetaRecommendationActionHistory] {
        try await get("/meta/recommendations/history?limit=\(limit)")
    }
    func metaLearning(from: Date, to: Date) async throws -> MetaLearningSummary {
        let f = DateFormatter.apiDay
        return try await get("/meta/learning?from=\(f.string(from: from))&to=\(f.string(from: to))")
    }
    func metaDailyPlan(from: Date, to: Date) async throws -> MetaDailyPlan {
        let f = DateFormatter.apiDay
        return try await get("/meta/daily-plan?from=\(f.string(from: from))&to=\(f.string(from: to))")
    }
    func metaWeekendCash(from: Date, to: Date) async throws -> MetaWeekendCash {
        let f = DateFormatter.apiDay
        return try await get("/meta/weekend-cash?from=\(f.string(from: from))&to=\(f.string(from: to))")
    }
    func metaApplyDailyPlan(_ body: MetaApplyDailyPlanRequest) async throws -> MetaApplyDailyPlanResult {
        let request = try jsonRequest(path: "/meta/daily-plan/apply", method: "POST", body: body)
        return try await perform(request)
    }
    func metaAdvisor(question: String, from: Date, to: Date) async throws -> MetaAdvisorAnswer {
        let f = DateFormatter.apiDay
        let request = try jsonRequest(
            path: "/meta/advisor",
            method: "POST",
            body: MetaAdvisorQuestionRequest(question: question, from: f.string(from: from), to: f.string(from: to))
        )
        return try await perform(request)
    }
    func metaAdvisorChat(limit: Int = 30) async throws -> [MetaAdvisorChatMessage] {
        try await get("/meta/advisor/chat?limit=\(limit)")
    }

    // MARK: - IA Speedwear
    func speedwearAIAsk(question: String) async throws -> SpeedwearAIAnswer {
        let request = try jsonRequest(path: "/speedwear-ai/chat", method: "POST", body: SpeedwearAIQuestionRequest(question: question))
        return try await perform(request)
    }

    func speedwearAIChat(limit: Int = 30) async throws -> [SpeedwearAIChatMessage] {
        try await get("/speedwear-ai/chat?limit=\(limit)")
    }

    // MARK: - Influencers
    func influencerSummary() async throws -> InfluencerSummary {
        try await get("/influencers/summary")
    }

    func influencers(stage: String? = nil, query: String? = nil) async throws -> [InfluencerProfile] {
        var params: [String] = []
        if let stage, !stage.isEmpty {
            params.append("stage=\(Self.queryValue(stage))")
        }
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            params.append("q=\(Self.queryValue(query))")
        }
        let suffix = params.isEmpty ? "" : "?\(params.joined(separator: "&"))"
        return try await get("/influencers\(suffix)")
    }

    func importInfluencerConversations(limit: Int = 10, includeWeak: Bool = true) async throws -> InfluencerImportResult {
        let request = try jsonRequest(path: "/meta/influencers/import-conversations", method: "POST", body: InfluencerImportRequest(limit: limit, includeWeak: includeWeak))
        return try await perform(request)
    }

    func syncInfluencerFulfillment() async throws -> InfluencerFulfillmentSyncResult {
        let request = try jsonRequest(path: "/influencers/sync-fulfillment", method: "POST", body: EmptyBody())
        return try await perform(request)
    }

    func createInfluencer(_ body: InfluencerSaveRequest) async throws -> InfluencerProfile {
        let request = try jsonRequest(path: "/influencers", method: "POST", body: body)
        return try await perform(request)
    }

    func updateInfluencer(id: String, body: InfluencerUpdateRequest) async throws -> InfluencerProfile {
        let request = try jsonRequest(path: "/influencers/\(Self.pathSegment(id))", method: "PATCH", body: body)
        return try await perform(request)
    }

    func markInfluencerCollaborationReceived(_ collabId: String) async throws -> InfluencerCollaboration {
        let request = try jsonRequest(path: "/influencers/collaborations/\(Self.pathSegment(collabId))/mark-received", method: "POST", body: EmptyBody())
        return try await perform(request)
    }

    func markInfluencerCollaborationContentReceived(_ collabId: String) async throws -> InfluencerCollaboration {
        let request = try jsonRequest(path: "/influencers/collaborations/\(Self.pathSegment(collabId))/mark-content-received", method: "POST", body: EmptyBody())
        return try await perform(request)
    }

    func bankDaily(from: Date, to: Date) async throws -> BankDailySummary {
        let formatter = DateFormatter.apiDay
        return try await get("/bank/daily?from=\(formatter.string(from: from))&to=\(formatter.string(from: to))")
    }

    private func patchTask(path: String) async throws {
        let request = try jsonRequest(path: path, method: "PATCH", body: EmptyBody())
        let _: EmptyResponse = try await perform(request)
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        var request = try request(path: path, method: "GET")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await perform(request)
    }

    private func jsonRequest<T: Encodable>(path: String, method: String, body: T, timeout: TimeInterval = 60) throws -> URLRequest {
        var request = try request(path: path, method: method, timeout: timeout)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    private func request(path: String, method: String, timeout: TimeInterval = 12) throws -> URLRequest {
        guard let url = URL(string: path, relativeTo: baseURL) else {
            throw APIClientError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let mobileApiKey, !mobileApiKey.isEmpty {
            request.setValue(mobileApiKey, forHTTPHeaderField: "X-API-Key")
        }
        return request
    }

    private func perform<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, response) = try await Self.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw APIClientError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIClientError.server(http.statusCode, Self.errorMessage(from: data))
        }
        if T.self == EmptyResponse.self, data.isEmpty {
            return EmptyResponse() as! T
        }
        return try JSONDecoder.api.decode(T.self, from: data.isEmpty ? Data("{}".utf8) : data)
    }

    private static func pathSegment(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? value
    }

    private static func queryValue(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
    }

    private static func errorMessage(from data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        if let apiError = try? JSONDecoder().decode(APIErrorResponse.self, from: data) {
            if let messages = apiError.messageArray {
                return messages.joined(separator: ", ")
            }
            return apiError.message
        }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - Meta Ads models
struct MetaDailySpend: Decodable {
    let date: String
    let spend: Double
    let currency: String
}

struct MetaAutopilotAction: Decodable, Identifiable {
    let adsetId: String?
    let name: String
    let campaign: String?
    let from: Double
    let to: Double
    let roas: Double?
    let purchases: Int
    var id: String { adsetId ?? name }
}
struct MetaAutopilotAdvice: Decodable, Identifiable {
    let name: String
    let campaign: String?
    let severity: String?
    let weak: Bool?
    let msg: String
    var id: String { name + msg }
}
struct MetaPauseWeakResult: Decodable { let pausedCount: Int }
struct MetaAutopilotProjection: Decodable {
    let raises: Int
    let extraDailySpend: Double
    let extraDailyRevenue: Double
    let extraDailyProfit: Double
    let monthlyExtraSpend: Double
    let monthlyExtraRevenue: Double
    let monthlyExtraProfit: Double
    let avgRoas: Double?
}
struct MetaAutopilot: Decodable {
    let mode: String
    let currentMode: String
    let ceiling: Double?
    let minRoas: Double?
    let totalDailyAfter: Double
    let actions: [MetaAutopilotAction]
    let advice: [MetaAutopilotAdvice]
    let projection: MetaAutopilotProjection?
    let lastRun: MetaAutopilotLastRun?
    let alerts: [String]?
}
struct MetaAutopilotModeRequest: Encodable { let mode: String }
struct MetaAutopilotAppliedNow: Decodable { let applied: Int }
struct MetaAutopilotModeResult: Decodable { let mode: String; let appliedNow: MetaAutopilotAppliedNow? }
struct MetaAutopilotLastRun: Decodable { let ranAt: String?; let action: String?; let message: String? }

struct MetaCampaign: Decodable, Identifiable {
    let id: String
    let name: String
    let status: String
    let objective: String?
    let spend: Double
    let impressions: Int
    let clicks: Int
    let ctr: Double?
    let cpc: Double?
    let reach: Int
    let purchases: Int
    let purchaseValue: Double
    let roas: Double?
}

struct MetaAdSet: Decodable, Identifiable {
    let id: String
    let name: String
    let status: String
    let effectiveStatus: String?
    let dailyBudget: Double?
    let lifetimeBudget: Double?
    let optimizationGoal: String?
    let billingEvent: String?
    let spend: Double
    let impressions: Int
    let clicks: Int
    let ctr: Double?
    let cpc: Double?
    let reach: Int
    let purchases: Int
    let purchaseValue: Double
    let roas: Double?
}

struct MetaAd: Decodable, Identifiable {
    let id: String
    let name: String
    let status: String
    let effectiveStatus: String?
    let adsetId: String?
    let creativeId: String?
    let creativeName: String?
    let thumbnailUrl: String?
    let spend: Double
    let impressions: Int
    let clicks: Int
    let ctr: Double?
    let cpc: Double?
    let reach: Int
    let purchases: Int
    let purchaseValue: Double
    let roas: Double?
}

struct AdsHealthCampaign: Decodable, Identifiable {
    let id: String
    let name: String
    let spend: Double
    let purchases: Int
    let roas: Double?
    let cpa: Double?
    let status: String
    let message: String
}

struct AdsHealth: Decodable {
    let from: String
    let to: String
    let currency: String
    let status: String        // GOOD | WATCH | BAD | INFO
    let headline: String
    let spend: Double
    let attributedRevenue: Double
    let roas: Double?
    let orders: Int
    let salesRevenue: Double
    let netMarginAfterAds: Double
    let marginPerOrder: Double?
    let breakEvenCpa: Double?
    let campaigns: [AdsHealthCampaign]
}

struct MetaRecommendation: Decodable, Identifiable {
    let id: String
    let targetType: String
    let targetId: String?
    let targetName: String
    let severity: String
    let title: String
    let reason: String
    let action: String
    let solution: String?
    let metricLabel: String
    let priority: Int
    let currentDailyBudget: Double?
    let suggestedDailyBudget: Double?

    var isAutomaticallyApplicable: Bool {
        guard targetId != nil else { return false }
        if severity == "PAUSE" { return targetType == "CAMPAIGN" || targetType == "ADSET" || targetType == "AD" }
        if severity == "SCALE" {
            return targetType == "CAMPAIGN" || targetType == "ADSET" || targetType == "AD"
        }
        if severity == "FIX" {
            return targetType == "CAMPAIGN" || targetType == "ADSET" || targetType == "AD"
        }
        return false
    }
}

struct MetaApplyRecommendationRequest: Encodable {
    let targetType: String
    let targetId: String
    let severity: String
    let suggestedDailyBudget: Double?
}

struct MetaApplyRecommendationResult: Decodable {
    let ok: Bool
    let applied: Bool
    let targetType: String?
    let targetId: String?
    let action: String?
    let suggestedDailyBudget: Double?
    let message: String
}

struct MetaRecommendationPreview: Decodable {
    let canApply: Bool
    let targetType: String
    let targetId: String
    let severity: String
    let currentDailyBudget: Double?
    let suggestedDailyBudget: Double?
    let currentStatus: String?
    let nextStatus: String?
    let impact: String
    let warnings: [String]
}

struct MetaRecommendationActionHistory: Decodable, Identifiable {
    let id: String
    let recommendationId: String?
    let targetType: String
    let targetId: String
    let severity: String
    let action: String
    let message: String
    let createdAt: Date
}

struct MetaLearningSummary: Decodable {
    let headline: String
    let bullets: [String]
    let nextAction: String
    let recommendationCount: Int
}

struct MetaDailyPlan: Decodable {
    let from: String
    let to: String
    let headline: String
    let items: [MetaDailyPlanItem]
    let totals: MetaDailyPlanTotals
}

struct MetaBillingStatus: Decodable {
    let configured: Bool
    let accountId: String?
    let accountName: String?
    let accountStatus: Int?
    let currency: String
    let balanceDue: Double
    let amountSpent: Double
    let spendCap: Double?
    let paymentLimit: Double
    let warningThreshold: Double
    let status: String
    let headline: String
    let action: String
}

struct MetaWeekendCash: Decodable {
    let from: String
    let to: String
    let currency: String
    let isWeekend: Bool
    let status: String
    let headline: String
    let spend: Double
    let salesRevenue: Double
    let pendingShopifyPayout: Double
    let maxWeekendSpend: Double
    let remainingWeekendSpend: Double
    let spendToSalesPct: Double?
    let activeCampaigns: Int
    let shouldScale: Bool
    let actions: [String]
}

struct MetaDailyPlanItem: Decodable, Identifiable {
    let recommendation: MetaRecommendation
    let preview: MetaRecommendationPreview?
    let canApply: Bool
    let skipReason: String?
    var id: String { recommendation.id }
}

struct MetaDailyPlanTotals: Decodable {
    let scale: Int
    let fix: Int
    let pause: Int
    let applicable: Int
    let blocked: Int
}

struct MetaApplyDailyPlanRequest: Encodable {
    let items: [MetaApplyRecommendationRequest]
}

struct MetaApplyDailyPlanResult: Decodable {
    let ok: Bool
    let applied: Int
    let failed: Int
    let message: String
}

private struct MetaAdvisorQuestionRequest: Encodable {
    let question: String
    let from: String
    let to: String
}

private struct SpeedwearAIQuestionRequest: Encodable {
    let question: String
}

struct MetaAdvisorMetric: Decodable, Identifiable {
    let label: String
    let value: String
    let tone: String
    var id: String { label }
}

struct MetaAdvisorCampaign: Decodable, Identifiable {
    let id: String
    let name: String
    let status: String
    let spend: Double
    let purchases: Int
    let roas: Double?
    let ctr: Double?
    let advice: String
}

struct MetaAdvisorActionSuggestion: Decodable, Identifiable {
    let id: String
    let label: String
    let detail: String
    let targetType: String
    let targetId: String
    let severity: String
    let suggestedDailyBudget: Double?

    var request: MetaApplyRecommendationRequest {
        MetaApplyRecommendationRequest(
            targetType: targetType,
            targetId: targetId,
            severity: severity,
            suggestedDailyBudget: suggestedDailyBudget
        )
    }
}

struct MetaAdvisorAnswer: Decodable {
    let from: String
    let to: String
    let question: String
    let headline: String
    let answer: String
    let confidence: String
    let nextActions: [String]
    let metrics: [MetaAdvisorMetric]
    let campaigns: [MetaAdvisorCampaign]
    let suggestedQuestions: [String]
    let actionSuggestions: [MetaAdvisorActionSuggestion]?
}

struct MetaAdvisorChatMessage: Decodable, Identifiable {
    let id: String
    let role: String
    let text: String
    let answer: MetaAdvisorAnswer?
    let createdAt: String
}

struct SpeedwearAIAnswer: Decodable {
    let from: String
    let to: String
    let question: String
    let domain: String?
    let title: String?
    let routedTo: String?
    let headline: String
    let answer: String
    let confidence: String
    let nextActions: [String]
    let metrics: [MetaAdvisorMetric]
    let campaigns: [MetaAdvisorCampaign]
    let suggestedQuestions: [String]
    let actionSuggestions: [MetaAdvisorActionSuggestion]?
    let permissions: [String]?
}

struct SpeedwearAIChatMessage: Decodable, Identifiable {
    let id: String
    let role: String
    let text: String
    let answer: SpeedwearAIAnswer?
    let createdAt: String
}

struct MetaCampaignDetail: Decodable {
    let from: String
    let to: String
    let campaign: MetaCampaign
    let createdTime: String?
    let updatedTime: String?
    let effectiveStatus: String?
    let adsets: [MetaAdSet]
    let ads: [MetaAd]
    let recommendations: [MetaRecommendation]?
}

struct MetaBestSeller: Decodable, Identifiable {
    let sku: String?
    let title: String
    let quantity: Int
    let revenue: Double
    var id: String { sku ?? title }
}

struct MetaSummary: Decodable {
    let from: String
    let to: String
    let configured: Bool
    let currency: String
    let spend: Double
    let attributedRevenue: Double
    let purchases: Int
    let roas: Double?
    let activeCampaigns: Int
    let campaigns: [MetaCampaign]
    let recommendations: [MetaRecommendation]?
    let bestSellers: [MetaBestSeller]
}

struct MetaTemplate: Decodable, Identifiable {
    let id: String
    let name: String
    let status: String
    let objective: String?
}

struct MetaCreateCampaignRequest: Encodable {
    let name: String
    let templateCampaignId: String?
    let objective: String?
    let dailyBudget: Double
    let message: String
    let headline: String?
    let description: String?
    let link: String
    let imageUrl: String
    let callToAction: String?
    let startTime: String?
}

struct MetaCreateCampaignResult: Decodable {
    let campaignId: String
    let adsetId: String
    let creativeId: String
    let adId: String
    let status: String
    let objective: String
    let note: String
}

private struct MetaStatusRequest: Encodable {
    let status: String
}

// MARK: - Influencers models
struct InfluencerSummary: Decodable {
    let influencers: Int
    let activeCollaborations: Int
    let awaitingContent: Int
    let pendingSubmissions: Int
    let packsShipped: Int
    let packsDelivered: Int
    let byStage: [String: Int]
    let byCollaborationStatus: [String: Int]
    let bySubmissionStatus: [String: Int]

    enum CodingKeys: String, CodingKey {
        case influencers, activeCollaborations, awaitingContent, pendingSubmissions, packsShipped, packsDelivered
        case byStage, byCollaborationStatus, bySubmissionStatus
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        influencers = try container.decodeIfPresent(Int.self, forKey: .influencers) ?? 0
        activeCollaborations = try container.decodeIfPresent(Int.self, forKey: .activeCollaborations) ?? 0
        awaitingContent = try container.decodeIfPresent(Int.self, forKey: .awaitingContent) ?? 0
        pendingSubmissions = try container.decodeIfPresent(Int.self, forKey: .pendingSubmissions) ?? 0
        packsShipped = try container.decodeIfPresent(Int.self, forKey: .packsShipped) ?? 0
        packsDelivered = try container.decodeIfPresent(Int.self, forKey: .packsDelivered) ?? 0
        byStage = try container.decodeIfPresent([String: Int].self, forKey: .byStage) ?? [:]
        byCollaborationStatus = try container.decodeIfPresent([String: Int].self, forKey: .byCollaborationStatus) ?? [:]
        bySubmissionStatus = try container.decodeIfPresent([String: Int].self, forKey: .bySubmissionStatus) ?? [:]
    }
}

struct InfluencerProfile: Decodable, Identifiable, Hashable {
    let id: String
    let igHandle: String
    let fullName: String?
    let manychatId: String?
    let followers: Int?
    let email: String?
    let stage: String
    let tags: [String]
    let notes: String?
    let lastMessage: String?
    let lastMessageAt: Date?
    let source: String?
    let detectionScore: Int
    let detectionReason: String?
    let suggestedAction: String?
    let firstDetectedAt: Date?
    let lastInboundAt: Date?
    let createdAt: Date?
    let updatedAt: Date?
    let collaborations: [InfluencerCollaboration]
    let submissions: [InfluencerSubmission]

    enum CodingKeys: String, CodingKey {
        case id, igHandle, fullName, manychatId, followers, email, stage, tags, notes, lastMessage, lastMessageAt
        case source, detectionScore, detectionReason, suggestedAction, firstDetectedAt, lastInboundAt
        case createdAt, updatedAt, collaborations, submissions
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        igHandle = try container.decodeIfPresent(String.self, forKey: .igHandle) ?? "sin_usuario"
        fullName = try container.decodeIfPresent(String.self, forKey: .fullName)
        manychatId = try container.decodeIfPresent(String.self, forKey: .manychatId)
        followers = try container.decodeIfPresent(Int.self, forKey: .followers)
        email = try container.decodeIfPresent(String.self, forKey: .email)
        stage = try container.decodeIfPresent(String.self, forKey: .stage) ?? "PROSPECT"
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        notes = try container.decodeIfPresent(String.self, forKey: .notes)
        lastMessage = try container.decodeIfPresent(String.self, forKey: .lastMessage)
        lastMessageAt = try container.decodeIfPresent(Date.self, forKey: .lastMessageAt)
        source = try container.decodeIfPresent(String.self, forKey: .source)
        detectionScore = try container.decodeIfPresent(Int.self, forKey: .detectionScore) ?? 0
        detectionReason = try container.decodeIfPresent(String.self, forKey: .detectionReason)
        suggestedAction = try container.decodeIfPresent(String.self, forKey: .suggestedAction)
        firstDetectedAt = try container.decodeIfPresent(Date.self, forKey: .firstDetectedAt)
        lastInboundAt = try container.decodeIfPresent(Date.self, forKey: .lastInboundAt)
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt)
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
        collaborations = try container.decodeIfPresent([InfluencerCollaboration].self, forKey: .collaborations) ?? []
        submissions = try container.decodeIfPresent([InfluencerSubmission].self, forKey: .submissions) ?? []
    }
}

struct InfluencerCollaboration: Decodable, Identifiable, Hashable {
    let id: String
    let influencerId: String
    let title: String
    let status: String
    let type: String
    let compensation: Double?
    let productSent: String?
    let deliverables: String?
    let discountCode: String?
    let requestedCode: String?
    let referralUrl: String?
    let affiliateId: String?
    let tier: String?
    let shopifyOrderName: String?
    let driveFolderUrl: String?
    let metaCampaignId: String?
    let fulfillment: InfluencerFulfillment?
    let deadline: Date?
    let openedAt: Date?
    let closedAt: Date?
    let notes: String?
    let createdAt: Date?
    let updatedAt: Date?
}

struct InfluencerFulfillment: Decodable, Hashable {
    let status: String
    let label: String
    let orderId: String?
    let orderNumber: String?
    let operationalStatus: String?
    let shipmentStatus: String?
    let trackingStatus: String?
    let trackingNumber: String?
    let trackingUrl: String?
    let carrier: String?
    let updatedAt: Date?
    let matchSource: String?
}

struct CrewApproveResult: Decodable {
    let ok: Bool
    let code: String?
    let referralUrl: String?
    let affiliateId: Int?
}

struct CrewPerfReferral: Decodable {
    let configured: Bool
    let code: String?
    let ordersCount: Int
    let salesTotal: Double
    let commission: Double
}
struct CrewPerfMetaCampaign: Decodable, Identifiable {
    let name: String
    let spend: Double
    let roas: Double?
    let purchases: Int
    var id: String { name }
}
struct CrewPerfMeta: Decodable {
    let spend: Double
    let purchases: Int
    let revenue: Double
    let campaigns: [CrewPerfMetaCampaign]
}
struct CrewPerformance: Decodable {
    let code: String?
    let referralUrl: String?
    let referral: CrewPerfReferral
    let meta: CrewPerfMeta
    let totalRevenue: Double
    let roas: Double?
    let status: String
    let headline: String
}

struct InfluencerSubmission: Decodable, Identifiable, Hashable {
    let id: String
    let influencerId: String
    let collaborationId: String?
    let videoUrl: String?
    let thumbnailUrl: String?
    let originalFilename: String?
    let mimeType: String?
    let fileSizeBytes: Int?
    let storageProvider: String?
    let source: String?
    let usageRights: String?
    let caption: String?
    let type: String
    let status: String
    let metaCampaignId: String?
    let receivedAt: Date?
    let approvedForAdsAt: Date?
    let notes: String?
    let createdAt: Date?
    let updatedAt: Date?
}

struct InfluencerImportRequest: Encodable {
    let limit: Int
    let includeWeak: Bool
}

struct InfluencerImportResult: Decodable {
    let ok: Bool
    let checked: Int
    let imported: Int
    let ignored: Int
    let failed: Int?
    let message: String?
}

struct InfluencerFulfillmentSyncResult: Decodable {
    let checked: Int
    let matched: Int
    let delivered: Int
    let updatedCollaborations: Int
    let unresolved: Int
}

struct InfluencerSaveRequest: Encodable {
    let igHandle: String
    let fullName: String?
    let followers: Int?
    let email: String?
    let stage: String?
    let tags: [String]?
    let notes: String?
    let source: String?
    let detectionScore: Int?
    let detectionReason: String?
    let suggestedAction: String?
    let lastMessage: String?
    let lastMessageAt: String?
    let firstDetectedAt: String?
    let lastInboundAt: String?
}

struct InfluencerUpdateRequest: Encodable {
    let stage: String?
    let notes: String?
    let lastMessage: String?
    let lastMessageAt: String?

    init(stage: String? = nil, notes: String? = nil, lastMessage: String? = nil, lastMessageAt: String? = nil) {
        self.stage = stage
        self.notes = notes
        self.lastMessage = lastMessage
        self.lastMessageAt = lastMessageAt
    }
}

struct ShelfItem: Decodable, Identifiable {
    let id: String
    let productTitle: String
    let sku: String?
    let color: String?
    let size: String
    let imageUrl: String?
    let quantity: Int
    let barcode: String?
    let salePrice: Double?
    let source: String?
    let barcodePrintedAt: String?
}
struct CreateShelfItemRequest: Encodable {
    let productTitle: String
    let sku: String?
    let shopifyProductId: String?
    let shopifyVariantId: String?
    let imageUrl: String?
    let color: String?
    let size: String
    let quantity: Int
}
struct ShelfCatalogVariant: Decodable, Identifiable {
    let id: String
    let title: String
    let sku: String?
    let price: Double?
    let compareAtPrice: Double?
    let available: Bool?
}
struct ShelfCatalogProduct: Decodable, Identifiable {
    let id: String
    let title: String
    let imageUrl: String?
    let imageUrls: [String]?
    let productType: String?
    let status: String?
    let sizes: [String]
    let variants: [ShelfCatalogVariant]
    func variant(for size: String) -> ShelfCatalogVariant? {
        if variants.count == 1 { return variants.first }
        let up = size.uppercased()
        return variants.first { v in
            v.title.uppercased().split(whereSeparator: { "/|,-".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }.contains(up)
        }
    }
}
struct CreateShelfUniqueProductRequest: Encodable {
    let sourceProductId: String
    let size: String
    let price: Double
    let compareAtPrice: Double?
    let condition: String
    let notes: String?
}
struct ShelfUniqueShopifyProduct: Decodable {
    let productId: String
    let variantId: String
    let sourceTitle: String
    let title: String
    let handle: String
    let sku: String
    let barcode: String
    let price: Double
    let compareAtPrice: Double?
    let imageUrl: String?
    let adminUrl: String?
}
struct ShelfUniqueProductResponse: Decodable {
    let shelfItem: ShelfItem
    let shopify: ShelfUniqueShopifyProduct
}
struct ShelfBarcodePrintRequestResponse: Decodable { let requested: Int }
private struct ShelfQtyRequest: Encodable { let quantity: Int }
struct ShelfFulfillLine: Decodable, Identifiable {
    let orderItemId: String
    let title: String
    let size: String?
    let sku: String?
    let quantity: Int
    let fromShelf: Int
    let imageUrl: String?
    var id: String { orderItemId }
}
struct ShelfFulfillOrder: Decodable, Identifiable {
    let orderId: String
    let orderNumber: String
    let customerName: String?
    let operationalStatus: String
    let totalUnits: Int
    let matchedUnits: Int
    let fulfillability: String
    let lines: [ShelfFulfillLine]
    var id: String { orderId }
}
struct ShelfFulfillable: Decodable {
    let shelfUnits: Int
    let orders: [ShelfFulfillOrder]
}

struct CarrierReturn: Decodable, Identifiable {
    let id: String
    let orderNumber: String
    let customerName: String?
    let customerEmail: String?
    let reason: String
    let status: String
    let feeAmount: Double
    let invoiceUrl: String?
    let newAddress: String?
    let notes: String?
    let createdAt: Date?
}
struct CreateCarrierReturnRequest: Encodable {
    let orderNumber: String
    let reason: String
    let notes: String?
}
struct CarrierByTrackingRequest: Encodable {
    let tracking: String
    let reason: String
}
struct CarrierDetectResult: Decodable {
    let detected: Bool
    let alreadyExists: Bool
    let carrierReturn: CarrierReturn
}
struct UpdateCarrierReturnRequest: Encodable {
    var status: String?
    var customerEmail: String?
    var reason: String?
    var notes: String?
    var newAddress: String?
}

private extension JSONDecoder {
    static var api: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)

            let fractionalFormatter = ISO8601DateFormatter()
            fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractionalFormatter.date(from: value) {
                return date
            }

            let isoFormatter = ISO8601DateFormatter()
            isoFormatter.formatOptions = [.withInternetDateTime]
            if let date = isoFormatter.date(from: value) {
                return date
            }

            if let day = DateFormatter.apiDay.date(from: value) {
                return day
            }

            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Fecha de API no valida: \(value)")
        }
        return decoder
    }
}

private extension DateFormatter {
    static let apiDay: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
}

private struct EmptyBody: Encodable {}
private struct EmptyResponse: Decodable {}
private struct BlockRequest: Encodable {
    let reason: String
}
private struct ScanLabelRequest: Encodable {
    let barcode: String
    let photoBase64: String?
}
private struct SetStockQuantityRequest: Encodable {
    let quantity: Int
}
struct CreateStockItemRequest: Encodable {
    let name: String
    let color: String?
    let size: String?
    let minStock: Int?
    let supplierSku: String?
}
private struct UpdateStockItemRequest: Encodable {
    let minStock: Int
}
private struct ManualPrintRequest: Encodable {
    let filename: String
    let pdfBase64: String
}
private struct MarkPreparedRequest: Encodable {
    let photoBase64: String?
}
private struct DamagedGarmentRequest: Encodable {
    let stockItemId: String
    let quantity: Int
    let reason: String?
}
private struct BankConnectRequest: Encodable {
    let institutionId: String
    let institutionName: String?
    let redirectUrl: String?
}
private struct BankSyncRequest: Encodable {
    let from: String?
    let to: String?
}

private struct BankExpenseAdviceRequest: Encodable {
    let amount: Double
    let concept: String?
}

struct ProductMappingSaveRequest: Encodable {
    let productName: String
    let productType: String?
    let color: String?
    let size: String?
    let sku: String?
    let subproductName: String
    let imageRef: String?
}

struct MappingWorkbench: Decodable {
    let mappings: [ProductMapping]
    let stockItems: [BlankSubproductOption]
    let unmapped: [UnmappedProduct]
}

struct ProductMapping: Decodable, Identifiable {
    let id: String
    let productName: String
    let productType: String?
    let color: String?
    let size: String?
    let sku: String
    let subproductName: String
    let imageRef: String?
}

struct BlankSubproductOption: Decodable, Identifiable {
    let id: String
    let sku: String
    let name: String
    let color: String?
    let size: String?
    let supplierSku: String?
}

struct UnmappedProduct: Decodable, Identifiable {
    var id: String { key }
    let key: String
    let productName: String
    let sku: String
    let productType: String?
    let color: String?
    let size: String?
    let variantTitle: String?
    let pendingQuantity: Int
    let orderNumbers: [String]
}

struct OrderPickingList: Decodable {
    let orderId: String
    let orderNumber: String
    let lines: [OrderPickingLine]
    let unmapped: [OrderPickingUnmapped]
}

struct OrderPickingLine: Decodable, Identifiable {
    var id: String { key }
    let key: String
    let kind: String
    let color: String
    let size: String
    let subproductName: String
    let sku: String?
    let stockItemId: String?
    let stockAvailable: Int
    let quantity: Int
    let orderItems: [OrderPickingSourceItem]
}

struct OrderPickingSourceItem: Decodable, Identifiable {
    let id: String
    let title: String
    let sku: String
    let quantity: Int
}

struct OrderPickingUnmapped: Decodable, Identifiable {
    var id: String { orderItemId }
    let orderItemId: String
    let title: String
    let sku: String
    let quantity: Int
}

private struct ScanStockReceiptRequest: Encodable {
    let rawText: String
    let photoBase64: String?
    let supplier: String?
}

private struct ConfirmStockReceiptRequest: Encodable {
    let lines: [StockReceiptConfirmLine]
}

private struct SupplierPurchaseOrderGenerateRequest: Encodable {
    let submit: Bool
    let purchaseMode: String
}

struct ExtraPurchaseLineRequest: Encodable {
    let stockItemId: String
    let quantity: Int
}

private struct ExtraPurchaseOrderRequest: Encodable {
    let lines: [ExtraPurchaseLineRequest]
    let comment: String?
}

enum SupplierPurchaseMode: String, CaseIterable, Identifiable {
    case normal = "NORMAL"
    case safetyStock = "SAFETY_STOCK"

    var id: String { rawValue }
}

struct SupplierPurchaseBudget: Decodable {
    struct Allocation: Decodable {
        let orderNumber: String
        let quantity: Int
    }
    let quantities: [String: Int]
    let total: Double
    let allocations: [Allocation]
}

struct SupplierPurchaseOrderActionResponse: Decodable {
    let status: String
    let order: SupplierPurchaseOrder?
}

struct SupplierPurchaseOrder: Decodable, Identifiable {
    let id: String
    let supplier: String
    let orderNumber: String
    let externalOrderId: String?
    let status: String
    let mode: String
    let orderDate: Date?
    let submittedAt: Date?
    let errorMessage: String?
    let orderNote: String?
    let purchaseMode: String?
    let costSummary: SupplierPurchaseCostSummary?
    let createdAt: Date?
    let lines: [SupplierPurchaseOrderLine]

    var totalQuantity: Int {
        lines.reduce(0) { $0 + $1.quantity }
    }
}

struct SupplierPurchaseCostSummary: Decodable {
    let currency: String
    let subtotal: Double
    let shippingCost: Double?
    let vatRate: Double
    let vatAmount: Double
    let total: Double
    let unpricedLines: Int
}

struct SupplierPurchaseOrderLine: Decodable, Identifiable {
    let id: String
    let supplierSku: String
    let name: String
    let color: String?
    let size: String?
    let quantity: Int
    let purchasePrice: Double?
    let supplierAvailableQuantity: Int?
    let supplierStockSpain24h: Int?
    let supplierStockCentral3To5Days: Int?
    let supplierStockSupplier5To20Days: Int?
}

struct ExtraPurchaseCatalog: Decodable {
    let supplier: String
    let currency: String
    let vatRate: Double
    let orderNote: String
    let groups: [ExtraPurchaseCatalogGroup]
}

struct ExtraPurchaseCatalogGroup: Decodable, Identifiable {
    let id: String
    let garmentType: String
    let modelCode: String
    let modelName: String
    let color: String
    let items: [ExtraPurchaseCatalogItem]
}

struct ExtraPurchaseCatalogItem: Decodable, Identifiable {
    var id: String { stockItemId }
    let stockItemId: String
    let supplierSku: String
    let name: String
    let size: String
    let unitPrice: Double
    let availableQuantity: Int?
    let stockSpain24h: Int?
    let stockCentral3To5Days: Int?
}

struct ManualPrintResponse: Decodable {
    let id: String
    let filename: String
}

struct EconomicsSummary: Decodable {
    let from: String
    let to: String
    let currency: String
    let grossRevenue: Double
    let itemsRevenue: Double
    let shippingRevenue: Double
    let totalDiscount: Double
    let shopifyFee: Double
    let productCost: Double
    let wasteCost: Double
    let shippingCost: Double
    let taxReserve: Double
    let replacementReserve: Double
    let taxReserveRate: Double
    let cashOut: Double
    let cashFree: Double
    let cashFreePct: Double?
    let cashStatus: String?
    let netMargin: Double
    let netMarginPct: Double?
    let shippingReserve: Double
    let adSpend: Double?
    let adsReserve: Double?
    let orderCount: Int
    let orders: [OrderBreakdown]
}

struct EmployeeRecord: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
    let role: String?
    let active: Bool
    let hourlyRate: Double
    let orderBonusRate: Double
    let marginShareRate: Double
    let notes: String?
    let openShift: EmployeeShift?
    let openWorkSession: EmployeeWorkSession?
}

struct EmployeeShift: Decodable, Identifiable, Hashable {
    let id: String
    let employeeId: String
    let startedAt: Date?
    let endedAt: Date?
    let breakMinutes: Int
}

struct EmployeeSummary: Decodable {
    let from: String
    let to: String
    let currency: String
    let maxLaborMarginRate: Double
    let totals: EmployeeSummaryTotals
    let employees: [EmployeeSummaryRow]
}

struct EmployeeSummaryTotals: Decodable {
    let hours: Double
    let shiftHours: Double?
    let orderHours: Double?
    let orderMinutes: Int?
    let orders: Int
    let units: Int
    let generatedMargin: Double
    let basePay: Double
    let orderBonus: Double
    let marginBonus: Double
    let suggestedPay: Double
    let laborCostPct: Double?
}

struct EmployeeSummaryRow: Decodable, Identifiable {
    var id: String { employee.id }
    let employee: EmployeeRecord
    let hours: Double
    let shiftHours: Double?
    let orderHours: Double?
    let orderMinutes: Int?
    let openShift: Bool
    let orders: Int
    let units: Int
    let generatedMargin: Double
    let basePay: Double
    let orderBonus: Double
    let marginBonus: Double
    let suggestedPay: Double
    let maxRecommendedByMargin: Double
    let laborCostPct: Double?
    let status: String
    let warning: String?
    let recentOrders: [EmployeeRecentOrder]
}

struct EmployeeRecentOrder: Decodable, Identifiable {
    let id: String
    let role: String
    let units: Int
    let minutesSpent: Int?
    let createdAt: Date?
    let orderId: String
    let orderNumber: String
    let customerName: String
}

struct EmployeeOrderContribution: Decodable {
    let id: String
    let employeeId: String
    let orderId: String
    let orderNumber: String
    let customerName: String
    let role: String
    let units: Int
    let minutesSpent: Int?
}

struct EmployeeWorkSession: Decodable, Identifiable, Hashable {
    let id: String
    let employeeId: String
    let role: String
    let orderIds: [String]
    let orderNumbers: [String]
    let startedAt: Date?
    let endedAt: Date?
}

struct EmployeeWorkSessionFinishResult: Decodable {
    let id: String
    let employeeId: String
    let role: String
    let orderIds: [String]
    let orderNumbers: [String]
    let startedAt: Date?
    let endedAt: Date?
    let totalMinutes: Int
}

struct EmployeeSaveRequest: Encodable {
    let name: String?
    let role: String?
    let active: Bool?
    let hourlyRate: Double?
    let orderBonusRate: Double?
    let marginShareRate: Double?
    let notes: String?

    init(name: String? = nil, role: String? = nil, active: Bool? = nil, hourlyRate: Double? = nil, orderBonusRate: Double? = nil, marginShareRate: Double? = nil, notes: String? = nil) {
        self.name = name
        self.role = role
        self.active = active
        self.hourlyRate = hourlyRate
        self.orderBonusRate = orderBonusRate
        self.marginShareRate = marginShareRate
        self.notes = notes
    }
}

struct EmployeeClockOutRequest: Encodable {
    let breakMinutes: Int
}

struct EmployeeManualHoursRequest: Encodable {
    let date: String
    let hours: Double
    let notes: String?
}

struct EmployeeAssignOrderRequest: Encodable {
    let orderNumber: String
    let role: String
    let units: Int
    let minutesSpent: Int
}

struct EmployeeStartWorkSessionRequest: Encodable {
    let orderIds: [String]
    let role: String
}

struct GrowthControlSummary: Decodable {
    let date: String
    let currency: String
    let status: String
    let headline: String
    let recommendation: String
    let bank: GrowthBankSummary
    let today: GrowthTodaySummary
    let pending: GrowthPendingSummary
    let purchases: GrowthPurchaseSummary
    let scale: GrowthScaleSummary
    let risks: [String]
    let actions: [GrowthAction]
}

struct GrowthBankSummary: Decodable {
    let balanceAvailable: Bool
    let balance: Double
    let safetyBuffer: Double
    let freeCash: Double
}

struct GrowthTodaySummary: Decodable {
    let revenue: Double
    let marginAfterAds: Double
    let orders: Int
    let adSpend: Double
    let roas: Double?
}

struct GrowthPendingSummary: Decodable {
    let orders: Int
    let blocked: Int
    let estimatedRevenue: Double
}

struct GrowthPurchaseSummary: Decodable {
    let units: Int
    let estimatedCost: Double
    let topItems: [GrowthPurchaseItem]
}

struct GrowthPurchaseItem: Decodable, Identifiable {
    var id: String { title }
    let title: String
    let quantity: Int
    let estimatedCost: Double
}

struct GrowthScaleSummary: Decodable {
    let freeAfterMandatory: Double
    let recommendedAdsBudget: Double
    let capacityRisk: Bool
}

struct GrowthAction: Decodable, Identifiable {
    var id: String { type + title }
    let type: String
    let title: String
    let priority: String
    let icon: String
}

struct OrderBreakdown: Decodable, Identifiable {
    var id: String { orderId }
    let orderId: String
    let orderNumber: String
    let customer: String
    let orderedAt: Date
    let currency: String
    let itemsRevenue: Double
    let shippingRevenue: Double
    let totalDiscount: Double
    let grossRevenue: Double
    let shopifyFee: Double
    let productCost: Double
    let wasteCost: Double
    let shippingCost: Double
    let taxReserve: Double
    let cashFree: Double
    let netMargin: Double
    let netMarginPct: Double?
    let items: [OrderItemBreakdown]
    let shipmentCostKnown: Bool
    let shippingCostSource: String?
    let hasItemPrices: Bool
}

struct OrderItemBreakdown: Decodable, Identifiable {
    var id: String { itemId }
    let itemId: String
    let sku: String
    let title: String
    let variantTitle: String?
    let color: String?
    let size: String?
    let quantity: Int
    let unitPrice: Double
    let unitCost: Double
    let costDescription: String
    let revenue: Double
    let cost: Double
    let margin: Double
    let marginPct: Double?
}

struct BankStatus: Decodable {
    let provider: String
    let configured: Bool
    let connections: Int?
    let accounts: Int?
}

struct BankInstitution: Decodable, Identifiable {
    let id: String
    let name: String
    let bic: String?
    let logo: String?
}

struct BankConnection: Decodable, Identifiable {
    let id: String
    let provider: String
    let institutionId: String
    let institutionName: String?
    let requisitionId: String
    let reference: String
    let link: String?
    let status: String
}

struct BankSyncResponse: Decodable {
    let imported: Int
    let accounts: Int
}

struct BankAccountsSummary: Decodable {
    let currency: String
    let totalBalance: Double
    let balanceAvailable: Bool?
    let accounts: [BankAccountSummary]
}

struct BankAccountSummary: Decodable, Identifiable {
    let id: String
    let providerAccountId: String
    let institutionName: String?
    let iban: String?
    let name: String
    let currency: String
    let ownerName: String?
    let product: String?
    let currentBalance: Double?
    let availableBalance: Double?
    let balanceUpdatedAt: Date?
    let balanceError: String?
    let balanceTypes: [String]?
    let connectedAt: Date?
    let lastSyncedAt: Date?
}

struct BankExpenseAdvice: Decodable {
    let currency: String
    let concept: String
    let amount: Double
    let verdict: String
    let headline: String
    let recommendation: String
    let currentBalance: Double
    let projectedBalance: Double
    let safetyBuffer: Double
    let freeAfterBuffer: Double
    let balanceAvailable: Bool?
    let recent30Days: BankCashStats
    let recent14Days: BankCashStats
    let isWeekend: Bool
    let reasons: [String]
}

struct BankCashStats: Decodable {
    let days: Int
    let income: Double
    let expense: Double
    let net: Double
    let count: Int
    let averageDailyNet: Double
}

struct BankDailySummary: Decodable {
    let currency: String
    let income: Double
    let expense: Double
    let net: Double
    let count: Int
    let byCategory: [String: Double]
    let transactions: [BankTransaction]
}

struct BankTransaction: Decodable, Identifiable {
    let id: String
    let bookingDate: Date
    let amount: Double
    let currency: String
    let description: String
    let counterpartyName: String?
    let category: String
    let orderNumber: String?
}

struct CashflowSummary: Decodable {
    let today: String
    let currency: String
    let receivedToday: Double
    let payouts: [CashflowPayout]
    let allocation: CashflowAllocation
    let fixedExpenses: FixedExpenseSummary?
    let pending: CashflowPending
    let scheduled: CashflowPending
}

struct FixedExpenseSaveRequest: Encodable {
    let name: String
    let category: String
    let amount: Double
    let currency: String?
    let dueDay: Int?
    let active: Bool?
    let matcher: String?
    let notes: String?
}

private struct FixedExpensePayRequest: Encodable {
    let period: String?
    let amount: Double?
}

private struct ExtremeSavingsContributionRequest: Encodable {
    let amount: Double
    let notes: String?
}

private struct ExtremeSavingsLiabilityPaymentRequest: Encodable {
    let amount: Double
}

struct FixedExpenseTemplate: Decodable, Identifiable {
    let name: String
    let category: String
    let icon: String
    var id: String { category + name }
}

struct FixedExpenseItem: Decodable, Identifiable {
    let id: String
    let name: String
    let category: String
    let amount: Double
    let currency: String
    let dueDay: Int?
    let active: Bool
    let matcher: String?
    let notes: String?
    let paid: Bool?
    let paidAt: Date?
    let paidAmount: Double?
    let paymentId: String?
    let paymentSource: String?
    let reconciliationStatus: String?
    let bankDescription: String?
    let rejectedAmount: Double?
    let effectiveAmount: Double?
    let createdAt: Date?
    let updatedAt: Date?
}

struct FixedExpenseSummary: Decodable {
    let period: String
    let currency: String
    let totalMonthly: Double
    let paid: Double
    let pending: Double
    let coverage: FixedExpenseCoverage?
    let activeCount: Int
    let paidCount: Int
    let autoReconciledCount: Int?
    let rejectedCount: Int?
    let items: [FixedExpenseItem]
    let upcoming: [FixedExpenseItem]
    let templates: [FixedExpenseTemplate]
}

struct FixedExpenseCoverage: Decodable {
    let totalMonthly: Double
    let covered: Double
    let pending: Double
    let coveragePct: Double
    let daysInMonth: Int
    let elapsedDays: Int
    let daysRemaining: Int
    let coveredUntilDay: Int
    let dailyRequired: Double
    let monthlyDailyTarget: Double
    let expectedCoveredByToday: Double
    let paceDelta: Double
    let paceStatus: String
    let headline: String
    let recommendation: String

    private enum CodingKeys: String, CodingKey {
        case totalMonthly, covered, pending, coveragePct, daysInMonth, elapsedDays, daysRemaining, coveredUntilDay
        case dailyRequired, monthlyDailyTarget, expectedCoveredByToday, paceDelta, paceStatus, headline, recommendation
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        totalMonthly = try container.decodeIfPresent(Double.self, forKey: .totalMonthly) ?? 0
        covered = try container.decodeIfPresent(Double.self, forKey: .covered) ?? 0
        pending = try container.decodeIfPresent(Double.self, forKey: .pending) ?? 0
        coveragePct = try container.decodeIfPresent(Double.self, forKey: .coveragePct) ?? 0
        daysInMonth = try container.decodeIfPresent(Int.self, forKey: .daysInMonth) ?? 30
        elapsedDays = try container.decodeIfPresent(Int.self, forKey: .elapsedDays) ?? 0
        daysRemaining = try container.decodeIfPresent(Int.self, forKey: .daysRemaining) ?? 0
        coveredUntilDay = try container.decodeIfPresent(Int.self, forKey: .coveredUntilDay) ?? 0
        dailyRequired = try container.decodeIfPresent(Double.self, forKey: .dailyRequired) ?? 0
        monthlyDailyTarget = try container.decodeIfPresent(Double.self, forKey: .monthlyDailyTarget) ?? 0
        expectedCoveredByToday = try container.decodeIfPresent(Double.self, forKey: .expectedCoveredByToday) ?? 0
        paceDelta = try container.decodeIfPresent(Double.self, forKey: .paceDelta) ?? 0
        paceStatus = try container.decodeIfPresent(String.self, forKey: .paceStatus) ?? "ON_TRACK"
        headline = try container.decodeIfPresent(String.self, forKey: .headline) ?? "Gastos fijos"
        recommendation = try container.decodeIfPresent(String.self, forKey: .recommendation) ?? "Revisa tus gastos fijos del mes."
    }
}

struct ExtremeSavingsSummary: Decodable {
    let currency: String
    let plan: ExtremeSavingsPlanProgress
    let bank: ExtremeSavingsBankSummary
    let revenue: ExtremeSavingsRevenue
    let costs: ExtremeSavingsCosts
    let allocation: ExtremeSavingsAllocation
    let currentMonth: ExtremeSavingsCurrentMonth
    let contributions: [ExtremeSavingsContribution]
}

struct ExtremeSavingsBankSummary: Decodable {
    let connected: Bool
    let balanceAvailable: Bool
    let currency: String
    let totalBalance: Double
    let operatingBalance: Double
    let detectedSavingsAmount: Double
    let recordedSavingsAmount: Double
    let effectiveSavingsAmount: Double
    let savingsSource: String
    let pendingFixedExpenses: Double
    let safetyBuffer: Double
    let protectedCash: Double
    let availableForAllocation: Double
    let cashShortfall: Double
    let accounts: [ExtremeSavingsBankAccount]
    let recommendation: String
}

struct ExtremeSavingsBankAccount: Decodable, Identifiable {
    let id: String
    let name: String
    let institutionName: String?
    let currency: String
    let balance: Double?
    let isSavings: Bool
    let balanceUpdatedAt: Date?
    let balanceError: String?
}

struct ExtremeSavingsPlanProgress: Decodable {
    let id: String
    let goalAmount: Double
    let savedAmount: Double
    let remainingGoal: Double
    let progressPct: Double
    let revenueStartAt: Date
    let monthsToGoal: Int?
    let targetDate: Date?
}

struct ExtremeSavingsRevenue: Decodable {
    let trackedRevenue: Double
    let reportedRevenue: Double
    let historicalRevenue: Double
    let source: String
    let monthsTracked: Int
    let averageMonthlyRevenue: Double
    let currentMonthRevenue: Double
    let orderCount: Int
}

struct ExtremeSavingsCosts: Decodable {
    let fixed: ExtremeSavingsFixedCosts
    let variable: ExtremeSavingsVariableCosts
    let liabilities: ExtremeSavingsLiabilities
}

struct ExtremeSavingsFixedCosts: Decodable {
    let monthlyTotal: Double
    let ratePct: Double
    let activeCount: Int
    let items: [ExtremeSavingsFixedItem]
}

struct ExtremeSavingsFixedItem: Decodable, Identifiable {
    let id: String
    let name: String
    let category: String
    let amount: Double
    let dueDay: Int?
    let active: Bool
    let notes: String?
    let paid: Bool?
    let paidAt: Date?
    let paidAmount: Double?
    let paymentSource: String?
    let reconciliationStatus: String?
    let bankDescription: String?
    let rejectedAmount: Double?
    let effectiveAmount: Double?
}

struct ExtremeSavingsVariableCosts: Decodable {
    let historicalTotal: Double
    let currentMonthTotal: Double
    let currentAdSpend: Double
    let ratePct: Double
    let items: [ExtremeSavingsVariableItem]
}

struct ExtremeSavingsVariableItem: Decodable, Identifiable {
    let id: String
    let name: String
    let amount: Double
    let unit: String
    let notes: String
}

struct ExtremeSavingsLiabilities: Decodable {
    let originalTotal: Double
    let paidTotal: Double
    let remainingTotal: Double
    let items: [ExtremeSavingsLiability]
}

struct ExtremeSavingsLiability: Decodable, Identifiable {
    let id: String
    let name: String
    let category: String
    let originalAmount: Double
    let paidAmount: Double
    let remainingAmount: Double
    let monthlyPayment: Double?
    let interestRate: Double?
    let priority: Int
    let notes: String?
}

struct ExtremeSavingsAllocation: Decodable {
    let variablePct: Double
    let fixedPct: Double
    let debtPct: Double
    let savingsPct: Double
    let operationsPct: Double
    let afterDebtSavingsPct: Double
    let monthlySavingsTarget: Double
    let perHundred: [ExtremeSavingsAllocationItem]
    let headline: String
    let recommendation: String
}

struct ExtremeSavingsAllocationItem: Decodable, Identifiable {
    let key: String
    let label: String
    let amount: Double
    let color: String
    var id: String { key }
}

struct ExtremeSavingsCurrentMonth: Decodable {
    let revenue: Double
    let variableCost: Double
    let fixedCost: Double
    let debtTarget: Double
    let savingsTarget: Double
    let safeSavings: Double
    let availableAfterMandatory: Double
}

struct ExtremeSavingsContribution: Decodable, Identifiable {
    let id: String
    let amount: Double
    let contributedAt: Date
    let notes: String?
}

struct CashflowPayout: Decodable, Identifiable {
    let id: String
    let date: String
    let amount: Double
    let currency: String
    let marked: Bool
    let shopifyFee: Double
    let refunds: Double
    let orders: [CashflowOrder]
    let salesDays: [CashflowSalesDay]
    let retroPreorder: RetroAstonPayout?
    let allocation: CashflowAllocation
}

struct CashflowOrder: Decodable {
    let orderNumber: String?
    let saleDate: String?
    let amount: Double
    let fee: Double
    let processedAt: String?
    let retroUnits: Int?
    let retroReserve: Double?
}

struct CashflowSalesDay: Decodable, Identifiable {
    var id: String { date }
    let date: String
    let orders: [CashflowOrder]
    let subtotal: Double
}

struct CashflowAllocation: Decodable {
    let taxReserve: Double
    let production: Double
    let shipping: Double
    let adsReserve: Double
    let retroPreorder: Double?
    let operationsReserve: Double?
    let variableReserve: Double?
    let debtReserve: Double?
    let savingsReserve: Double?
    let fixedReserve: Double?
    let variableBreakdown: CashflowVariableBreakdown?
    let cashFree: Double
}

struct CashflowVariableBreakdown: Decodable {
    let production: Double
    let shipping: Double
    let taxes: Double
}

struct SalesCashflowSummary: Decodable {
    let title: String
    let currency: String
    let assumptions: [String]
    let totals: SalesCashflowTotals
    let recommendation: String
    let scenarios: [SalesCashflowScenario]
}

struct SalesCashflowTotals: Decodable {
    let grossRevenue: Double
    let productCost: Double
    let shippingCost: Double
    let shopifyFee: Double
    let taxReserve: Double
    let cashFree: Double
    let netMargin: Double
    let fixedExpensesPending: Double
    let protectedCashFree: Double
    let cashFreePct: Double?
}

struct SalesCashflowScenario: Decodable, Identifiable {
    let id: String
    let title: String
    let description: String
    let units: Int
    let grossRevenue: Double
    let productCost: Double
    let wasteCost: Double
    let shippingCost: Double
    let shopifyFee: Double
    let taxReserve: Double
    let netMargin: Double
    let cashFree: Double
    let marginPct: Double?
    let cashStatus: String
}

struct CashflowPending: Decodable {
    let amount: Double
    let payouts: [CashflowPayout]
}

struct RetroAstonPayout: Decodable {
    let units: Int
    let reserve: Double
    let unitCost: Double
    let totalCommitment: Double
    let sellingPrice: Double
}

private struct PreorderPaymentRequest: Encodable {
    let amount: Double?
}

struct RetroAstonPlan: Decodable {
    let key: String
    let title: String
    let currency: String
    let totalCommitment: Double
    let installmentAmount: Double
    let scheduledTotal: Double
    let adjustmentAmount: Double
    let unitCost: Double
    let sellingPrice: Double
    let soldUnits: Int
    let orderCount: Int
    let totalReservedFromSales: Double
    let paidTotal: Double
    let fundAvailable: Double
    let remainingCommitment: Double
    let coveredTotal: Double
    let nextMilestone: RetroAstonMilestone?
    let missingForNext: Double
    let canPayNext: Bool
    let milestones: [RetroAstonMilestone]
}

struct RetroAstonMilestone: Decodable, Identifiable {
    var id: Int { milestone }
    let milestone: Int
    let label: String
    let amount: Double
    let currency: String
    let paid: Bool
    let paidAt: Date?
    let paidAmount: Double?
    let notes: String?
}

struct FulfillableLine: Decodable {
    let key: String
    let subproductName: String
    let color: String
    let size: String
    let required: Int
    let available: Int
    let canFulfill: Bool
}

enum Fulfillability: String, Decodable {
    case full = "FULL"
    case partial = "PARTIAL"
    case none = "NONE"
}

struct FulfillableOrderItem: Decodable, Identifiable {
    let id: String
    let title: String
    let variantTitle: String?
    let sku: String
    let quantity: Int
    let color: String?
    let size: String?
    let unitPrice: Double?
    let imageUrl: String?
}

struct FulfillableOrder: Decodable, Identifiable {
    let orderId: String
    let orderNumber: String
    let customer: String
    let operationalStatus: String
    let orderedAt: Date
    let fulfillability: Fulfillability
    let fulfillableItems: Int
    let totalItems: Int
    let lines: [FulfillableLine]
    let items: [FulfillableOrderItem]
    var id: String { orderId }
}

struct FulfillableSummary: Decodable {
    let full: Int
    let partial: Int
    let none: Int
}

struct FulfillableOrdersResponse: Decodable {
    let orders: [FulfillableOrder]
    let summary: FulfillableSummary
}

struct AllocationPlan: Decodable {
    let currency: String
    let rates: AllocationRates
    let payouts: [PayoutAllocation]
}

struct AllocationRates: Decodable {
    let taxReserve: Double
    let production: Double
    let shipping: Double
    let cashFree: Double
}

struct PayoutAllocation: Decodable, Identifiable {
    let id: String
    let date: String
    let description: String
    let totalAmount: Double
    let allocation: AllocationBreakdown
}

struct AllocationBreakdown: Decodable {
    let taxReserve: Double
    let production: Double
    let shipping: Double
    let adsReserve: Double?
    let cashFree: Double
}

struct ProductMarginRow: Decodable, Identifiable {
    var id: String { sku }
    let sku: String
    let title: String
    let quantity: Int
    let revenue: Double
    let cost: Double
    let margin: Double
    let marginPct: Double?
}

struct ShopifyPayoutsSummary: Decodable {
    let currency: String
    let payoutCount: Int
    let totalAmount: Double
    let totalCharges: Double
    let totalRefunds: Double
    let totalFees: Double
    let totalEstimatedMargin: Double
    let payouts: [ShopifyPayout]
}

struct ShopifyPayout: Decodable, Identifiable {
    let id: String
    let status: String
    let date: String
    let currency: String
    let amount: Double
    let charges: Double
    let refunds: Double
    let fees: Double
    let net: Double
    let estimatedMargin: Double
    let lines: [ShopifyPayoutLine]
}

struct ShopifyPayoutLine: Decodable, Identifiable {
    let id: String
    let processedAt: Date
    let orderNumber: String?
    let type: String
    let amount: Double
    let fee: Double
    let net: Double
    let currency: String
    let sourceOrderId: String?
    let orderId: String?
    let margin: Double?
    let productCost: Double?
    let shippingCost: Double?
}

struct FinalizedShipmentItem: Decodable, Identifiable {
    let id: String
    let sku: String
    let title: String
    let variantTitle: String?
    let quantity: Int
    let color: String?
    let size: String?
    let unitPrice: Double?
    let imageUrl: String?
}

struct FinalizedShipment: Decodable, Identifiable {
    let id: String
    let orderId: String
    let orderNumber: String
    let customer: String
    let shippingMethod: String
    let trackingNumber: String?
    let trackingUrl: String?
    let carrier: String?
    let status: String
    let trackingStatus: String?
    let hasPhoto: Bool
    let hasOrderPhoto: Bool?
    let packagePhotoAt: Date?
    let preparedAt: Date?
    let finalizedAt: Date?
    let cost: Double?
    let createdAt: Date
    let updatedAt: Date
    let items: [FinalizedShipmentItem]
}

struct FinalizedDailySummary: Decodable {
    let timezone: String
    let total: Int
    let days: [FinalizedDailyCount]
}

struct FinalizedDailyCount: Decodable, Identifiable {
    let date: String
    let count: Int

    var id: String { date }
}

struct ShipmentTrackingResponse: Decodable {
    let shipmentId: String
    let trackingNumber: String?
    let trackingUrl: String?
    let status: String?
    let carrier: String?
    let events: [TrackingEvent]
    let cached: Bool?
    let error: String?
}

struct TrackingEvent: Decodable, Identifiable {
    var id: String { (at ?? "") + "-" + (status ?? message ?? "") }
    let status: String?
    let message: String?
    let at: String?
}
// MARK: - Returns

struct ReturnOrderItem: Decodable, Identifiable {
    let id: String
    let quantity: Int
    let reason: String
    let replacementTitle: String?
    let orderItem: ReturnOrderItemDetails?

    struct ReturnOrderItemDetails: Decodable {
        let title: String?
        let variantTitle: String?
        let sku: String?
        let imageUrl: String?
    }

    var title: String { orderItem?.title ?? "Artículo" }
    var variantTitle: String? { orderItem?.variantTitle }
    var sku: String? { orderItem?.sku }
    var imageUrl: String? { orderItem?.imageUrl }
}

struct ReturnRecord: Decodable, Identifiable {
    let id: String
    let shopifyOrderNumber: String
    let customerName: String
    let customerEmail: String
    let type: String
    let status: String
    let paymentStatus: String
    let trackingNumber: String?
    let carrier: String?
    let labelUrl: String?
    let checkoutUrl: String?
    let createdAt: Date
    let receivedAt: Date?
    let verificationStatus: String?
    let verificationNotes: String?
    let totalAmount: Double
    let refundAmount: Double
    let items: [ReturnOrderItem]
}

struct VerifyReturnRequest: Encodable {
    let verificationStatus: String
    let verificationNotes: String?
}

private struct APIErrorResponse: Decodable {
    let message: String?
    let messageArray: [String]?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        message = try? container.decode(String.self, forKey: .message)
        messageArray = try? container.decode([String].self, forKey: .message)
    }

    private enum CodingKeys: String, CodingKey {
        case message
    }
}

struct ShipmentDTO: Decodable {
    let id: String?
    let trackingNumber: String?
    let carrier: String?
    let labelUrl: String?
    let status: String?
}

private struct OrderDTO: Decodable {
    let id: String
    let shopifyOrderId: String?
    let orderNumber: String
    let customerName: String
    let shippingMethod: String
    let operationalStatus: String
    let priorityLevel: String
    let orderedAt: Date?
    let preparedAt: Date?
    let internalDeadlineAt: Date?
    let items: [OrderItemDTO]?
    let shipments: [ShipmentDTO]?

    var workshopOrder: WorkshopOrder {
        WorkshopOrder(
            remoteID: id,
            number: orderNumber,
            customer: customerName,
            shippingMethod: shippingMethod,
            status: OrderStatus(apiValue: operationalStatus),
            priority: PriorityLevel(apiValue: priorityLevel),
            deadline: internalDeadlineAt?.formattedDeadline ?? "Sin deadline",
            items: items?.map(\.workshopItem) ?? [],
            tracking: shipments?.compactMap(\.trackingNumber).first,
            source: (shopifyOrderId ?? "").hasPrefix("sheet:") ? .sheet : .shopify,
            printStatus: WorkshopOrder.PrintStatus(shipments: shipments ?? []),
            createdAt: orderedAt,
            preparedAt: preparedAt
        )
    }
}

private struct OrderItemDTO: Decodable {
    let id: String
    let title: String
    let variantTitle: String?
    let sku: String?
    let quantity: Int
    let imageUrl: String?
    let imageUrlsJson: [String]?

    var workshopItem: WorkshopOrderItem {
        let urls = (imageUrlsJson ?? [imageUrl].compactMap { $0 }).compactMap(URL.init(string:))
        return WorkshopOrderItem(
            id: id,
            title: title,
            variantTitle: variantTitle,
            sku: sku ?? "",
            quantity: quantity,
            imageURL: urls.first,
            imageURLs: urls
        )
    }
}

private struct TaskDTO: Decodable {
    let id: String
    let order: OrderRefDTO?
    let orderId: String?
    let title: String
    let sku: String?
    let productName: String
    let color: String?
    let size: String?
    let quantity: Int
    let status: String
    let priorityLevel: String
    let internalDeadlineAt: Date?
    let blockedReason: String?

    var workshopTask: WorkshopTask {
        WorkshopTask(
            remoteID: id,
            orderRemoteID: orderId ?? order?.id,
            orderNumber: order?.orderNumber ?? "Pedido",
            productName: productName.isEmpty ? title : productName,
            sku: sku ?? "",
            color: color ?? "",
            size: size ?? "",
            quantity: quantity,
            status: TaskStatus(apiValue: status),
            priority: PriorityLevel(apiValue: priorityLevel),
            deadline: internalDeadlineAt?.formattedDeadline ?? "Sin deadline",
            blockedReason: blockedReason
        )
    }
}

private struct OrderRefDTO: Decodable {
    let id: String
    let orderNumber: String
}

private struct StockDTO: Decodable {
    let sku: String
    let name: String
    let minStock: Int
    let levels: [StockLevelDTO]?

    var stockRows: [StockRow] {
        guard let levels, !levels.isEmpty else {
            return [StockRow(sku: sku, name: name, location: "Sin ubicacion", quantity: 0, minStock: minStock)]
        }
        return levels.map {
            StockRow(sku: sku, name: name, location: $0.location?.code ?? $0.location?.name ?? "Sin ubicacion", quantity: $0.quantity, minStock: minStock)
        }
    }
}

private struct StockLevelDTO: Decodable {
    let quantity: Int
    let location: LocationDTO?
}

private struct LocationDTO: Decodable {
    let code: String?
    let name: String?
}

private struct PurchaseNeedDTO: Decodable {
    let supplierSku: String?
    let recommendedPurchaseQuantity: Int
    let supplierAvailableQuantity: Int?
    let stockItem: StockItemRefDTO?

    var purchaseNeed: PurchaseNeed {
        PurchaseNeed(
            supplierSku: supplierSku ?? stockItem?.supplierSku ?? "SIN-SKU",
            name: stockItem?.name ?? "Articulo",
            quantity: recommendedPurchaseQuantity,
            supplierAvailable: supplierAvailableQuantity ?? 0
        )
    }
}

private struct StockItemRefDTO: Decodable {
    let name: String
    let supplierSku: String?
}

private struct PurchaseMatrixDTO: Decodable {
    let groups: [PurchaseMatrixGroupDTO]
}

private struct PurchaseMatrixGroupDTO: Decodable {
    let key: String
    let garmentType: String
    let color: String
    let title: String
    let theme: PurchaseMatrixThemeDTO
    let sizes: [PurchaseMatrixEntryDTO]

    var purchaseMatrixGroup: PurchaseMatrixGroup {
        PurchaseMatrixGroup(
            key: key,
            title: title,
            garmentType: garmentType,
            color: color,
            backgroundHex: theme.background,
            foregroundHex: theme.foreground,
            entries: sizes.map(\.purchaseMatrixEntry)
        )
    }
}

private struct PurchaseMatrixThemeDTO: Decodable {
    let background: String
    let foreground: String
}

private struct PurchaseMatrixEntryDTO: Decodable {
    let size: String
    let subproductName: String?
    let sku: String?
    let supplierSku: String?
    let stockItemId: String?
    let pendingOrderNeed: Int
    let demandOrders: [PurchaseDemandOrderDTO]?
    let currentInternalStock: Int
    let minStockTarget: Int
    let isBestSellerSafetyStock: Bool?
    let alreadyOrderedQuantity: Int?
    let recommendedPurchaseQuantity: Int
    let supplierAvailableQuantity: Int?
    let imageRef: String?

    var purchaseMatrixEntry: PurchaseMatrixEntry {
        PurchaseMatrixEntry(
            size: size,
            subproductName: subproductName ?? size,
            sku: sku,
            supplierSku: supplierSku,
            stockItemId: stockItemId,
            pendingOrderNeed: pendingOrderNeed,
            demandOrders: demandOrders?.map(\.purchaseDemandOrder) ?? [],
            currentInternalStock: currentInternalStock,
            minStockTarget: minStockTarget,
            isBestSellerSafetyStock: isBestSellerSafetyStock ?? false,
            alreadyOrderedQuantity: alreadyOrderedQuantity ?? 0,
            recommendedPurchaseQuantity: recommendedPurchaseQuantity,
            supplierAvailableQuantity: supplierAvailableQuantity,
            imageRef: imageRef
        )
    }
}

private struct PurchaseDemandOrderDTO: Decodable {
    let orderId: String
    let orderNumber: String
    let customerName: String
    let orderItemId: String
    let title: String
    let sku: String?
    let quantity: Int

    var purchaseDemandOrder: PurchaseDemandOrder {
        PurchaseDemandOrder(
            orderId: orderId,
            orderNumber: orderNumber,
            customerName: customerName,
            orderItemId: orderItemId,
            title: title,
            sku: sku ?? "",
            quantity: quantity
        )
    }
}

private struct DtfPrintJobDTO: Decodable {
    let id: String
    let sku: String
    let designName: String
    let imageUrl: String?
    let quantity: Int
    let status: String
    let orderNumbers: [String]?
    let createdAt: Date?
    let printedAt: Date?
    let errorMessage: String?

    var dtfPrintJob: DtfPrintJob {
        DtfPrintJob(
            id: id,
            sku: sku,
            designName: designName,
            imageUrl: imageUrl,
            quantity: quantity,
            status: status,
            orderNumbers: orderNumbers ?? [],
            createdAt: createdAt,
            printedAt: printedAt,
            errorMessage: errorMessage
        )
    }
}

private struct DtfPrintGenerateResultDTO: Decodable {
    let created: [DtfPrintJobDTO]?
    let skipped: [DtfPrintSkippedDTO]?

    var dtfPrintGenerateResult: DtfPrintGenerateResult {
        DtfPrintGenerateResult(createdCount: created?.count ?? 0, skippedCount: skipped?.count ?? 0)
    }
}

private struct DtfPrintSkippedDTO: Decodable {
    let sku: String?
    let reason: String?
}

extension PriorityLevel {
    init(apiValue: String) {
        switch apiValue.uppercased() {
        case "CRITICAL": self = .critical
        case "HIGH": self = .high
        case "LOW": self = .low
        case "BLOCKED": self = .blocked
        default: self = .normal
        }
    }
}

extension TaskStatus {
    init(apiValue: String) {
        switch apiValue.uppercased() {
        case "IN_PROGRESS": self = .inProgress
        case "DONE": self = .done
        case "BLOCKED": self = .blocked
        default: self = .pending
        }
    }

    var apiValue: String {
        switch self {
        case .pending: "PENDING"
        case .inProgress: "IN_PROGRESS"
        case .done: "DONE"
        case .blocked: "BLOCKED"
        }
    }
}

extension OrderStatus {
    init(apiValue: String) {
        switch apiValue.uppercased() {
        case "WAITING_STOCK", "BLOCKED": self = .waitingStock
        case "READY_FOR_LABEL": self = .readyForLabel
        case "PICKED": self = .picked
        case "WAITING_PICKING": self = .waitingPicking
        case "IN_PRODUCTION": self = .inProduction
        case "PRODUCED": self = .produced
        case "LABEL_CREATED": self = .labelCreated
        case "SHIPPED": self = .shipped
        case "CANCELLED": self = .cancelled
        default: self = .waitingProduction
        }
    }
}

private extension Date {
    var formattedDeadline: String {
        formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }
}
