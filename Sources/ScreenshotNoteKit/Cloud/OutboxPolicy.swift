import Foundation

/// Fronta outboxu, pro kterou se rozhoduje o chybě API.
enum OutboxOperation: Equatable {
  /// Nahrání relace (PUT /uploads); `addition` = doplnění existující relace, `team` = týmová složka.
  case upload(addition: Bool, team: Bool)
  /// Úprava textu (PATCH /sessions/{id}).
  case edit
  /// Změna štítků (PATCH /sessions/{id}/tags).
  case tags
  /// Mazání příloh kontextu (DELETE /sessions/{id}/attachments/{index}/{kind}).
  case removal
  /// Příloha nahrávané relace (PUT /sessions/{id}/attachments/{index}/{kind}) po commitu.
  case attachment
}

/// Proč se položka odkládá do Odložených; každá fronta k tomu má vlastní hlášku.
enum OutboxParkCause: Equatable {
  case sessionTrashed, folderTrashed, notFound, roleForbidden, rejected, folderRequired, teamUnavailable, conflict,
    cannotExtend
}

/// Co udělat s chybou API. Jedna tabulka pro všechny fronty (nález M1 auditu 15. 12.); rozdíly mezi frontami jsou řádky
/// v `OutboxPolicy.disposition`, ne rozjeté `catch` větve.
enum OutboxDisposition: Equatable {
  /// Cíl na serveru ověřeně není; položka je vyřízená (mazání příloh).
  case done
  /// Odložit do Odložených s důvodem; opakování nepomůže.
  case park(OutboxParkCause)
  /// Tarif nebo úložiště: odstup jen pro knihovnu položky, fronta pokračuje.
  case cooldown
  /// Relace se mezitím změnila jinde: načíst ji, sloučit a poslat znovu.
  case rebase
  /// Podsložka nové relace zmizela: nahrát do kořene složky.
  case toFolderRoot
  /// Příloha nahrávané relace se vynechá s hláškou; relace se nahrála bez ní.
  case skip
  /// Obecná chyba: odstup podle `CloudLibrary.classify` (zastavení fronty, opakování, po několika pokusech odložení).
  case retry
}

enum OutboxPolicy {
  /// Rozhodnutí pro chybu jedné položky fronty. Nezávisí na síti ani na stavu fronty, testuje se jako tabulka.
  /// Holá nebo HTML 404 a 405 (proxy, nasazení) jsou všude přechodné; konečná je jen ověřená 404 z API (`not_found`).
  static func disposition(for error: Error, operation: OutboxOperation) -> OutboxDisposition {
    guard let failure = error as? CloudFailure, failure.status != 0 else { return .retry }
    let status = failure.status
    if case .attachment = operation {
      // Odmítnutí přílohy (i 403 zařízení bez práva, jako dřív) relaci neblokuje: příloha se vynechá.
      return [400, 402, 403, 404, 413, 415].contains(status) || failure.has(.sessionTrashed) ? .skip : .retry
    }
    if failure.isQuota { return operation == .removal ? .retry : .cooldown }
    if failure.isRoleForbidden { return .park(.roleForbidden) }
    switch operation {
    case .upload(let addition, let team):
      switch status {
      case 400: return failure.has(.folderRequired) ? .park(.folderRequired) : .retry
      case 404 where failure.isConfirmedNotFound:
        return team ? .park(.teamUnavailable) : addition ? .park(.cannotExtend) : .retry
      case 409:
        if failure.has(.sessionChanged) { return addition ? .rebase : .retry }
        if failure.has(.subfolderNotFound) { return .toFolderRoot }
        if failure.has(.folderTrashed) { return .park(.folderTrashed) }
        if failure.has(.sessionTrashed) { return .park(.sessionTrashed) }
        if failure.has(.jobConflict) { return .park(.conflict) }
        return .retry
      default: return .retry
      }
    case .edit:
      switch status {
      case 400, 413: return .park(.rejected)
      case 404 where failure.isConfirmedNotFound: return .park(.notFound)
      case 409:
        if failure.has(.sessionChanged) { return .rebase }
        return failure.has(.sessionTrashed, .folderTrashed) ? .park(.sessionTrashed) : .retry
      default: return .retry
      }
    case .tags:
      switch status {
      case 400: return failure.has(.invalidLabel, .invalidParameters) ? .park(.rejected) : .retry
      case 404 where failure.isConfirmedNotFound: return .park(.notFound)
      // Limit štítků: web před katalogem kódů posílá 409 resource_limit, nový web 409 tag_limit.
      case 409 where failure.has(.groupConflict, .tagLimit, .resourceLimit): return .park(.rejected)
      case 409 where failure.has(.sessionTrashed, .folderTrashed): return .park(.sessionTrashed)
      default: return .retry
      }
    case .removal:
      switch status {
      case 404 where failure.isConfirmedNotFound: return .done
      // Rozhodnutí 15. 12.: neplatný požadavek a zařízení bez práva odloží; koš a souběh (409) počkají ve frontě.
      case 400, 403: return .park(.rejected)
      default: return .retry
      }
    // Přílohy rozhoduje začátek funkce.
    case .attachment: return .retry
    }
  }
}

extension CloudFailure {
  /// Chyba z větví `.park` a `.cooldown`: `OutboxPolicy.disposition` je vrací jen pro `CloudFailure` se statusem.
  /// Kdyby se to změnilo, fronta nespadne: jiná chyba se zabalí s textem a statusem 0 (místo `as!`).
  static func of(_ error: Error) -> CloudFailure { error as? CloudFailure ?? CloudFailure(error.localizedDescription) }
}
