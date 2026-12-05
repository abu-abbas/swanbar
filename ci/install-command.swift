// Print the app's actual privileged command, using an independently chosen expected
// CDHash so install-test.sh can exercise it without a graphical authorization prompt.
@main
struct InstallCommandFixture {
    static func main() {
        let arguments = CommandLine.arguments
        precondition(arguments.count == 3 || (arguments.count == 4 && arguments[3] == "--allow-disconnect"))
        print(InstallCommand.make(
            bundlePath: arguments[1],
            expectedCDHash: arguments[2],
            allowDisconnect: arguments.count == 4
        ))
    }
}
