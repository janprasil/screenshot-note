import Foundation

// Štítky relace v Markdownu; formát a pořadí stejné jako web (lib/tag-model.ts).
let maxTagPart=40
private let tagLetters="ßàáâãäåæçèéêëìíîïðñòóôõöøùúûüýþÿāăąćĉċčďđēĕėęěĝğġģĥħĩīĭįıĳĵķĺļľŀłńņňŋōŏőœŕŗřśŝşšţťŧũūŭůűųŵŷźżž"
private let tagPartExpression=try! NSRegularExpression(pattern:"^[a-z0-9._"+NSRegularExpression.escapedPattern(for:tagLetters)+"-]{1,\(maxTagPart)}$")

func normalizeTagLabel(_ value:String)->String{value.trimmingCharacters(in:.whitespacesAndNewlines).precomposedStringWithCanonicalMapping.lowercased()}

/// Platný popisek v normalizované podobě (`skupina:hodnota` nebo `hodnota`), jinak nil.
func validTagLabel(_ value:String)->String? {
 let clean=normalizeTagLabel(value)
 guard !clean.isEmpty,clean.count<=maxTagPart*2+1 else{return nil}
 let parts=clean.components(separatedBy:":")
 guard parts.count<=2,parts.allSatisfy({tagPartExpression.firstMatch(in:$0,range:NSRange(location:0,length:($0 as NSString).length)) != nil}) else{return nil}
 return clean
}

private let tagCollation=Locale(identifier:"en")
/// Pořadí jako webové compareTags: skupiny abecedně, bez skupiny na konci.
func compareTagLabels(_ a:String,_ b:String)->Bool {
 func split(_ label:String)->(String?,String){let parts=label.components(separatedBy:":");return parts.count==2 ? (parts[0],parts[1]):(nil,label)}
 let (ga,na)=split(a),(gb,nb)=split(b)
 if ga != gb {
  guard let ga else{return false};guard let gb else{return true}
  return ga.compare(gb,locale:tagCollation) == .orderedAscending
 }
 let order=na.compare(nb,locale:tagCollation)
 // Shodné podle jazyka (např. ĳ a ij) se řadí podle kódových bodů, aby výstup byl stálý.
 return order == .orderedSame ? a<b:order == .orderedAscending
}
func sortedTags(_ tags:[String])->[String]{Array(Set(tags)).sorted(by:compareTagLabels)}
/// Hodnota pro {tags}: seřazené popisky oddělené čárkou a mezerou.
func tagsMarkdown(_ tags:[String])->String{sortedTags(tags).joined(separator:", ")}

/// Popisky z řádku {tags}; prázdné části se vynechají, neplatné zůstávají beze změny.
func parseTagsValue(_ value:String)->[String] {
 value.components(separatedBy:",").map{$0.trimmingCharacters(in:.whitespaces)}.filter{!$0.isEmpty}.map{validTagLabel($0) ?? $0}
}

private let sessionVariableExpression=try! NSRegularExpression(pattern:"\\{(?:title|screenshots|text|comments|author|context|issues)\\}")
/// Řádek s {tags} nenese jinou proměnnou relace (jako webové validTagLines).
func validTagLines(_ template:String)->Bool {
 template.components(separatedBy:"\n").allSatisfy{!$0.contains("{tags}") || sessionVariableExpression.firstMatch(in:$0,range:NSRange(location:0,length:($0 as NSString).length))==nil}
}
/// Šablona bez řádků s {tags}: s řádkem zmizí následující prázdný, jinak předchozí prázdný (jako webové dropTagLines, včetně bloků a \\r\\n).
func templateWithoutTags(_ template:String)->String {
 guard template.contains("{tags}") else{return template}
 // Řádky i se znakem konce řádku; prázdný řádek je právě "\n" nebo "\r\n".
 func blank(_ line:String)->Bool{line.unicodeScalars.elementsEqual("\n".unicodeScalars) || line.unicodeScalars.elementsEqual("\r\n".unicodeScalars)}
 var lines:[String]=[],current=""
 for scalar in template.unicodeScalars{current.unicodeScalars.append(scalar);if scalar=="\n"{lines.append(current);current=""}}
 if !current.isEmpty{lines.append(current)}
 var i=0
 while i<lines.count {
  guard lines[i].contains("{tags}") else{i+=1;continue}
  // Řádek s jinou proměnnou zůstane, zmizí z něj jen {tags}.
  if !validTagLines(lines[i]){lines[i]=lines[i].replacingOccurrences(of:"{tags}",with:"");i+=1;continue}
  // Souvislý blok řádků se štítky se bere jako jeden řádek.
  var end=i+1;while end<lines.count,lines[end].contains("{tags}"),validTagLines(lines[end]){end+=1}
  lines.removeSubrange(i..<end)
  if i<lines.count,blank(lines[i]){lines.remove(at:i)}
  else if i>0,blank(lines[i-1]){lines.remove(at:i-1);i-=1}
 }
 return lines.joined()
}

/// Dřívější vestavěná šablona (s {comments}, bez štítků) se vykresluje a čte jako současná.
func effectiveSessionTemplate(_ template:String)->String{template==previousDefaultMarkdownTemplate ? defaultMarkdownTemplate:template}
/// Vestavěná šablona tak, jak ji vrací API (webové compatibleSessionTemplate).
func compatibleSessionTemplate(_ template:String)->String{template==defaultMarkdownTemplate ? previousDefaultMarkdownTemplate:template}
