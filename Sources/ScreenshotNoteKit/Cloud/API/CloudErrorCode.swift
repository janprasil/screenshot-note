// Generated from screenshot-note-web (web/lib/api-errors.ts, web/scripts/gen-error-codes.mjs). Do not edit by hand.
/// REST API error code from the web catalog; a code the catalog does not know is `.unknown`.
enum CloudErrorCode: Hashable {
  /// The request is malformed: wrong content type, unknown keys or invalid values.
  case invalidParameters
  /// The subfolder name breaks the naming rules.
  case invalidSubfolderName
  /// The tag label has invalid characters or more than one colon.
  case invalidLabel
  /// The template contains HTML, foreign images, unsafe links or plugin code blocks.
  case templateActive
  /// A new session needs a cloud folder.
  case folderRequired
  /// The uploaded file does not match the declared size or SHA-256.
  case imageMismatch
  /// The bearer token is missing, invalid or expired.
  case unauthorized
  /// The action needs an active plan; some actions also allow the trial, others (public links) need a paid plan.
  case planRequired
  /// Uploading needs an active cloud plan or trial.
  case billingUploadDenied
  /// The credential has no active access for this request: not a paired app with the needed permission, a revoked device, or no read access.
  case deviceForbidden
  /// The team role does not allow this change.
  case roleForbidden
  /// The session, folder or other target does not exist or is not visible to the caller.
  case notFound
  /// The request body did not arrive in time.
  case timeout
  /// The account is being deleted.
  case accountDeleting
  /// AI titles are switched off for the whole service.
  case aiDisabled
  /// The client showed an outdated AI notice; its consent does not count.
  case aiNoticeOutdated
  /// Storage usage could not be checked; retry later.
  case billingUsageUnknown
  /// Another operation on the same target is running.
  case busy
  /// The session has the most comments allowed.
  case commentLimit
  /// The folder is already being copied.
  case copyRunning
  /// The folder changed elsewhere; reload and retry.
  case folderConflict
  /// The folder has more sessions than one copy allows.
  case folderCopyLimit
  /// The library has the most folders allowed.
  case folderLimit
  /// Another folder already uses the name.
  case folderNameTaken
  /// The target cloud folder no longer exists or belongs to another account.
  case folderNotFound
  /// The folder is in the trash.
  case folderTrashed
  /// Two tags from one group were added together.
  case groupConflict
  /// The session has the most images allowed.
  case imageLimit
  /// The upload conflicts with an existing upload job or request ID.
  case jobConflict
  /// The item already has a share link for the other audience.
  case linkExists
  /// The session location changed elsewhere.
  case locationConflict
  /// The pairing request is no longer open.
  case pairingClosed
  /// The parent subfolder no longer exists.
  case parentNotFound
  /// The session changed elsewhere; download it again and retry.
  case sessionChanged
  /// The session is in the trash.
  case sessionTrashed
  /// The account has the most active share links allowed.
  case shareLinkLimit
  /// The subfolder structure changed elsewhere; reload and retry.
  case subfolderConflict
  /// Subfolders would be nested too deep.
  case subfolderDepthLimit
  /// The folder has the most subfolders allowed.
  case subfolderLimit
  /// Another subfolder at the same level uses the name.
  case subfolderNameTaken
  /// The subfolder still contains sessions or subfolders.
  case subfolderNotEmpty
  /// The target subfolder does not exist in the session folder.
  case subfolderNotFound
  /// The session or library has the most tags allowed.
  case tagLimit
  /// The templates changed elsewhere; reload and retry.
  case templatesConflict
  /// The confirmed title does not match the session title.
  case titleMismatch
  /// Some content uses a format the operation cannot handle.
  case unsupported
  /// The upload is not complete; retry its status.
  case uploadIncomplete
  /// Images were uploaded out of order.
  case uploadOrder
  /// The upload attempt is closed.
  case uploadExpired
  /// The request body, a single field or the total size of the images is too large.
  case resourceLimit
  /// The upload, folder copy or longer text exceeds the free cloud storage of the plan.
  case billingStorageLimit
  /// The image is larger than allowed.
  case imageTooLarge
  /// The file is not an accepted image or does not match the declared image (PNG checks).
  case invalidImage
  /// The image is smaller than the minimum size.
  case imageTooSmall
  /// The assembled video failed the content check (format, size, SHA-256 or limits); the upload was deleted.
  case invalidVideo
  /// Too many requests; retry after Retry-After.
  case rateLimited
  /// The daily limit is reached; retry after Retry-After.
  case dailyLimit
  /// Too many downloads; retry after Retry-After.
  case downloadLimit
  /// The service failed or the feature is off; retry later.
  case serviceUnavailable
  /// Cloud folders are not available right now.
  case foldersUnavailable
  /// AI titles are not available right now.
  case aiTitleUnavailable
  /// Default titles are not available right now.
  case defaultTitleUnavailable
  /// Copying folders is not available right now.
  case folderCopyUnavailable
  case unknown(String)
  /// Digest of the web catalog this enum was generated from.
  static let catalogDigest = "4234ab4cc743a781"
  static let known: [CloudErrorCode] = [
    .invalidParameters, .invalidSubfolderName, .invalidLabel, .templateActive, .folderRequired, .imageMismatch,
    .unauthorized, .planRequired, .billingUploadDenied, .deviceForbidden, .roleForbidden, .notFound, .timeout,
    .accountDeleting, .aiDisabled, .aiNoticeOutdated, .billingUsageUnknown, .busy, .commentLimit, .copyRunning,
    .folderConflict, .folderCopyLimit, .folderLimit, .folderNameTaken, .folderNotFound, .folderTrashed, .groupConflict,
    .imageLimit, .jobConflict, .linkExists, .locationConflict, .pairingClosed, .parentNotFound, .sessionChanged,
    .sessionTrashed, .shareLinkLimit, .subfolderConflict, .subfolderDepthLimit, .subfolderLimit, .subfolderNameTaken,
    .subfolderNotEmpty, .subfolderNotFound, .tagLimit, .templatesConflict, .titleMismatch, .unsupported,
    .uploadIncomplete, .uploadOrder, .uploadExpired, .resourceLimit, .billingStorageLimit, .imageTooLarge,
    .invalidImage, .imageTooSmall, .invalidVideo, .rateLimited, .dailyLimit, .downloadLimit, .serviceUnavailable,
    .foldersUnavailable, .aiTitleUnavailable, .defaultTitleUnavailable, .folderCopyUnavailable,
  ]
  init(_ raw: String) {
    switch raw {
    case "invalid_parameters": self = .invalidParameters
    case "invalid_subfolder_name": self = .invalidSubfolderName
    case "invalid_label": self = .invalidLabel
    case "template_active": self = .templateActive
    case "folder_required": self = .folderRequired
    case "image_mismatch": self = .imageMismatch
    case "unauthorized": self = .unauthorized
    case "plan_required": self = .planRequired
    case "billing_upload_denied": self = .billingUploadDenied
    case "device_forbidden": self = .deviceForbidden
    case "role_forbidden": self = .roleForbidden
    case "not_found": self = .notFound
    case "timeout": self = .timeout
    case "account_deleting": self = .accountDeleting
    case "ai_disabled": self = .aiDisabled
    case "ai_notice_outdated": self = .aiNoticeOutdated
    case "billing_usage_unknown": self = .billingUsageUnknown
    case "busy": self = .busy
    case "comment_limit": self = .commentLimit
    case "copy_running": self = .copyRunning
    case "folder_conflict": self = .folderConflict
    case "folder_copy_limit": self = .folderCopyLimit
    case "folder_limit": self = .folderLimit
    case "folder_name_taken": self = .folderNameTaken
    case "folder_not_found": self = .folderNotFound
    case "folder_trashed": self = .folderTrashed
    case "group_conflict": self = .groupConflict
    case "image_limit": self = .imageLimit
    case "job_conflict": self = .jobConflict
    case "link_exists": self = .linkExists
    case "location_conflict": self = .locationConflict
    case "pairing_closed": self = .pairingClosed
    case "parent_not_found": self = .parentNotFound
    case "session_changed": self = .sessionChanged
    case "session_trashed": self = .sessionTrashed
    case "share_link_limit": self = .shareLinkLimit
    case "subfolder_conflict": self = .subfolderConflict
    case "subfolder_depth_limit": self = .subfolderDepthLimit
    case "subfolder_limit": self = .subfolderLimit
    case "subfolder_name_taken": self = .subfolderNameTaken
    case "subfolder_not_empty": self = .subfolderNotEmpty
    case "subfolder_not_found": self = .subfolderNotFound
    case "tag_limit": self = .tagLimit
    case "templates_conflict": self = .templatesConflict
    case "title_mismatch": self = .titleMismatch
    case "unsupported": self = .unsupported
    case "upload_incomplete": self = .uploadIncomplete
    case "upload_order": self = .uploadOrder
    case "upload_expired": self = .uploadExpired
    case "resource_limit": self = .resourceLimit
    case "billing_storage_limit": self = .billingStorageLimit
    case "image_too_large": self = .imageTooLarge
    case "invalid_image": self = .invalidImage
    case "image_too_small": self = .imageTooSmall
    case "invalid_video": self = .invalidVideo
    case "rate_limited": self = .rateLimited
    case "daily_limit": self = .dailyLimit
    case "download_limit": self = .downloadLimit
    case "service_unavailable": self = .serviceUnavailable
    case "folders_unavailable": self = .foldersUnavailable
    case "ai_title_unavailable": self = .aiTitleUnavailable
    case "default_title_unavailable": self = .defaultTitleUnavailable
    case "folder_copy_unavailable": self = .folderCopyUnavailable
    default: self = .unknown(raw)
    }
  }
  var rawValue: String {
    switch self {
    case .invalidParameters: "invalid_parameters"
    case .invalidSubfolderName: "invalid_subfolder_name"
    case .invalidLabel: "invalid_label"
    case .templateActive: "template_active"
    case .folderRequired: "folder_required"
    case .imageMismatch: "image_mismatch"
    case .unauthorized: "unauthorized"
    case .planRequired: "plan_required"
    case .billingUploadDenied: "billing_upload_denied"
    case .deviceForbidden: "device_forbidden"
    case .roleForbidden: "role_forbidden"
    case .notFound: "not_found"
    case .timeout: "timeout"
    case .accountDeleting: "account_deleting"
    case .aiDisabled: "ai_disabled"
    case .aiNoticeOutdated: "ai_notice_outdated"
    case .billingUsageUnknown: "billing_usage_unknown"
    case .busy: "busy"
    case .commentLimit: "comment_limit"
    case .copyRunning: "copy_running"
    case .folderConflict: "folder_conflict"
    case .folderCopyLimit: "folder_copy_limit"
    case .folderLimit: "folder_limit"
    case .folderNameTaken: "folder_name_taken"
    case .folderNotFound: "folder_not_found"
    case .folderTrashed: "folder_trashed"
    case .groupConflict: "group_conflict"
    case .imageLimit: "image_limit"
    case .jobConflict: "job_conflict"
    case .linkExists: "link_exists"
    case .locationConflict: "location_conflict"
    case .pairingClosed: "pairing_closed"
    case .parentNotFound: "parent_not_found"
    case .sessionChanged: "session_changed"
    case .sessionTrashed: "session_trashed"
    case .shareLinkLimit: "share_link_limit"
    case .subfolderConflict: "subfolder_conflict"
    case .subfolderDepthLimit: "subfolder_depth_limit"
    case .subfolderLimit: "subfolder_limit"
    case .subfolderNameTaken: "subfolder_name_taken"
    case .subfolderNotEmpty: "subfolder_not_empty"
    case .subfolderNotFound: "subfolder_not_found"
    case .tagLimit: "tag_limit"
    case .templatesConflict: "templates_conflict"
    case .titleMismatch: "title_mismatch"
    case .unsupported: "unsupported"
    case .uploadIncomplete: "upload_incomplete"
    case .uploadOrder: "upload_order"
    case .uploadExpired: "upload_expired"
    case .resourceLimit: "resource_limit"
    case .billingStorageLimit: "billing_storage_limit"
    case .imageTooLarge: "image_too_large"
    case .invalidImage: "invalid_image"
    case .imageTooSmall: "image_too_small"
    case .invalidVideo: "invalid_video"
    case .rateLimited: "rate_limited"
    case .dailyLimit: "daily_limit"
    case .downloadLimit: "download_limit"
    case .serviceUnavailable: "service_unavailable"
    case .foldersUnavailable: "folders_unavailable"
    case .aiTitleUnavailable: "ai_title_unavailable"
    case .defaultTitleUnavailable: "default_title_unavailable"
    case .folderCopyUnavailable: "folder_copy_unavailable"
    case .unknown(let raw): raw
    }
  }
  /// HTTP status of the code from the catalog; nil for an unknown code.
  var status: Int? {
    switch self {
    case .invalidParameters, .invalidSubfolderName, .invalidLabel, .templateActive, .folderRequired, .imageMismatch: 400
    case .unauthorized: 401
    case .planRequired, .billingUploadDenied: 402
    case .deviceForbidden, .roleForbidden: 403
    case .notFound: 404
    case .timeout: 408
    case .accountDeleting, .aiDisabled, .aiNoticeOutdated, .billingUsageUnknown, .busy, .commentLimit, .copyRunning,
      .folderConflict, .folderCopyLimit, .folderLimit, .folderNameTaken, .folderNotFound, .folderTrashed,
      .groupConflict, .imageLimit, .jobConflict, .linkExists, .locationConflict, .pairingClosed, .parentNotFound,
      .sessionChanged, .sessionTrashed, .shareLinkLimit, .subfolderConflict, .subfolderDepthLimit, .subfolderLimit,
      .subfolderNameTaken, .subfolderNotEmpty, .subfolderNotFound, .tagLimit, .templatesConflict, .titleMismatch,
      .unsupported, .uploadIncomplete, .uploadOrder:
      409
    case .uploadExpired: 410
    case .resourceLimit, .billingStorageLimit, .imageTooLarge: 413
    case .invalidImage, .imageTooSmall: 415
    case .invalidVideo: 422
    case .rateLimited, .dailyLimit, .downloadLimit: 429
    case .serviceUnavailable, .foldersUnavailable, .aiTitleUnavailable, .defaultTitleUnavailable,
      .folderCopyUnavailable:
      503
    case .unknown: nil
    }
  }
}
