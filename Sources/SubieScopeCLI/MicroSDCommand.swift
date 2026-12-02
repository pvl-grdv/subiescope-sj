import Foundation
import SSMKit

func runMicroSDCommand(_ arguments: [String]) {
    let help = "usage: subiescope-cli microsd prepare-adc DIRECTORY"
    if arguments == ["help"] || arguments == ["--help"] {
        print(help)
        return
    }
    guard arguments.count == 2, arguments[0] == "prepare-adc", !arguments[1].isEmpty else { fail(help) }
    do {
        let directory = URL(fileURLWithPath: arguments[1], isDirectory: true)
        let file = try OpenPortStandalone.prepareADC(in: directory)
        print("Created ADC-only configuration at \(file.path)")
    } catch {
        fail(error.localizedDescription)
    }
}
