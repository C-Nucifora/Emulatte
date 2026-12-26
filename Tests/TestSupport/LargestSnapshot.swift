import Foundation

/// The largest accessibility snapshot that the guest sends: 6,000 nodes in chains of 100 views
/// below one window, with 58 three-byte characters in each view, which nearly fills its 1 MiB of
/// text. `A11yCostTest.java` measures the guest's half of the same screen.
package func largestAccessibilitySnapshot(seq: Int = 1, text: String = "語") -> Data {
  let count = 6_000
  let chain = 100
  let value = String(repeating: text, count: 58)
  let roots = stride(from: 2, through: count, by: chain).map(String.init).joined(separator: ",")
  var nodes = [
    #"{"id":1,"role":"window","bounds":[0,0,1080,2400],"children":[\#(roots)]}"#
  ]
  for id in 2...count {
    let last = (id - 1) % chain == 0 || id == count
    nodes.append(
      #"{"id":\#(id),"role":"text","bounds":[0,0,1080,2400],"children":[\#(last ? "" : "\(id + 1)")],"value":"\#(value)"}"#)
  }
  return Data(
    (#"{"v":1,"ok":true,"event":"snapshot","seq":\#(seq),"roots":[1],"focus":null,"truncated":false,"nodes":["#
      + nodes.joined(separator: ",") + "]}").utf8)
}

/// The median and the slowest of some repeated work.
package func printCost(_ name: String, _ times: [Duration]) {
  let sorted = times.sorted()
  print("cost: \(name) \(sorted[sorted.count / 2]) (first \(times[0]), slowest \(sorted[sorted.count - 1]))")
}
