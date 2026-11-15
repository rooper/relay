import AppKit
import RelayLab

// Lab scenarios for RelayUI components, run by scripts/gate.sh. Each area
// registers its scenarios in its own file under Scenarios/.
MainActor.assumeIsolated {
    let all: [any LabScenario] = FoundationScenarios.all + ListScenarios.all + ThreadScenarios.all + ComposeScenarios.all + ContactsScenarios.all
    LabRunner.main(all)
}
