// Test vocabulary for the dictionary corrector: made-up product, model, command and folder names
// with the same shapes as a real setup (a seed of names, three computers' slash commands, model
// names and folders). Mirrors the fixture of the TypeScript corrector this code was ported from,
// with every name replaced.

import Testing
@testable import UtterCore

enum NeutralVocabulary {
    static let seed: [Vocabulary.Word] = [
        .init(text: "qix", heardAs: ["quiche", "kwix"]),
        .init(text: "qix remote", heardAs: ["kicks remote", "six remote", "kix remote", "kwix remote"]),
        .init(text: "qix mobile app", heardAs: ["six mobile app", "kicks mobile app"]),
        .init(text: "Jiv"),
        .init(text: "Exaline", heardAs: ["exalean", "exa line", "exa lean", "XLA"]),
        .init(text: "Arcodyne"),
        .init(text: "ExaTree", heardAs: ["exa tree"]),
        .init(text: "Opalstar", heardAs: ["pal star"]),
        .init(text: "Granite"),
        .init(text: "Granite Cloud"),
        .init(text: "Feedz"),
        .init(text: "Gridbot", heardAs: ["grid bot"]),
        .init(text: "GridBots", heardAs: ["grid bots"]),
        .init(text: "Hyperwren", heardAs: ["hyper wren"]),
        .init(text: "Mango"),
        .init(text: "Sunday"),
        .init(text: "labbox", heardAs: ["lab box", "lob box", "lapbox", "l box"]),
        .init(text: "Mac mini"),
        .init(text: "Velorum"),
        .init(text: "Dub"),
        .init(text: "DubLang", heardAs: ["dub lang"]),
        .init(text: "Nova"),
        .init(text: "Zephra"),
        .init(text: "Corvane"),
        .init(text: "SkyForge", heardAs: ["sky forge"]),
        .init(text: "qv4", heardAs: ["qv four"]),
        .init(text: "MiniDB", heardAs: ["mini db", "many db"]),
        .init(text: "Railgate", heardAs: ["rail gate", "rail gait"]),
        .init(text: "Quickstep"),
        .init(text: "Rollout"),
        .init(text: "Vikta"),
        .init(text: "Postgres"),
        .init(text: "QMS"),
        .init(text: "TBX"),
        .init(text: "GitHub"),
    ]

    static let skills: [String] = [
        "add-widget", "brew-tea", "build-v2", "check-status", "checkin",
        "clean-cache", "deploy-app", "deploy-app-dry-run", "draft-email", "generate-qix-changelog",
        "generate-weekly-report", "jiv-mobile", "make-report", "plan-trip", "review-code",
        "run-tests", "sync-notes", "tidy-inbox", "use-nova", "use-zephra",
        "water-plants", "write-docs",
    ]
    static let prompts: [String] = ["checkin", "generate-weekly-report", "jiv", "jiv-mobile", "make-report", "build-v2"]
    static let builtins: [String] = ["compact", "model", "name", "new", "thinking"]

    static let commands: [Vocabulary.Command] =
        builtins.map { .init(name: $0, source: .builtin) }
        + [.init(name: "mcp", source: .extension)]
        + skills.map { .init(name: "skill:" + $0, source: .skill) }
        + prompts.map { .init(name: $0, source: .prompt) }

    static let models: [String] = [
        "Corvane 3.1", "corvane", "corvane-3", "zephra", "brisk", "open-oss-120b",
        "SkyForge V2", "Tessel-5", "Mirabel Mx2", "Kodo K2", "Quorra Coder Next", "Lamina 4 Maverick",
        "GPT-9 Nova", "GPT-9 Orvex", "GPT-9 Solano", "GPT-10 Vantor", "auto", "SkyForge V4 Flash",
        "Acme Corvane 3.1", "Acme Zephra 2", "Acme Brisk 4.5", "GPT-10.1 Solano",
    ]

    static let folders: [String] = [
        "acme", "qix", "qix-remote", "qix-hub", "granite-mobile", "Granite", "feedz",
        "gridbots", "hyperwren", "mango", "opal-star", "opal-star-exatree", "exatree", "dub",
        "qms", "site-agent", "site-ui", "cloud-api", "cloud-ui", "labboxes", "homelab",
        "quickstep", "vikta", "infra-tools", "robot-arm", "garden-sensor", "label-printer", "sourdough",
        "docs-site", "weather-station", "vm-manager", "invoice-tool", "landing-page", "jivplayground", "notes",
        "dotfiles",
    ]

    /// Three computers: one with everything, one with a few folders, one with a little.
    static let sources: [Vocabulary.Source] = [
        .init(name: "WORK-MAC", commands: commands, models: models, folders: folders),
        .init(name: "buildbox-west", commands: commands, models: models, folders: ["acme", "qix", "feedz"]),
        .init(name: "mac-mini", commands: Array(commands.prefix(8)), models: Array(models.prefix(4)), folders: ["farm"]),
    ]

    static func dictionary(words: [Vocabulary.Word] = [], sources: [Vocabulary.Source] = sources) -> CompiledDictionary {
        CompiledDictionary(words: words, sources: sources, seed: seed)
    }

    static let fixture = dictionary()
}

/// Dictation as an engine wrote it (`heard`) and what was said (`want`). `want == heard`: nothing
/// may change. `miss`: a misrecognition the dictionary deliberately leaves (an ordinary English word).
enum NeutralCorpus {
    struct Case: Sendable, CustomTestStringConvertible {
        var heard: String
        var want: String
        var miss = false
        var testDescription: String { heard }
    }

    static let cases: [Case] = [
        .init(heard: "do we have any Jiv Ultra or Chiv Ultrafast or Jiv like Sidebar.",
              want: "do we have any Jiv Ultra or Jiv Ultrafast or Jiv like Sidebar."),
        .init(heard: "the one we made for the big arcodine bill final um demo.",
              want: "the one we made for the big Arcodyne bill final um demo."),
        .init(heard: "I don't really care about the piles, the they're not arcodine.",
              want: "I don't really care about the piles, the they're not Arcodyne."),
        .init(heard: "make a fence around like the area that is XLine and then establish it",
              want: "make a fence around like the area that is Exaline and then establish it"),
        .init(heard: "we always do the autonomous um arcodine delivery vehicles.",
              want: "we always do the autonomous um Arcodyne delivery vehicles."),
        .init(heard: "Can we have a skill on the Lob box to just put this machine up?",
              want: "Can we have a skill on the labbox to just put this machine up?"),
        .init(heard: "what's this called powered by victa. So I need you to",
              want: "what's this called powered by Vikta. So I need you to"),
        .init(heard: "one of the conversations in Kicks Remote in the iOS app.",
              want: "one of the conversations in qix remote in the iOS app."),
        .init(heard: "the session that was doing the six remote app that we published",
              want: "the session that was doing the qix remote app that we published"),
        .init(heard: "even though if I'm on rail gate, I will still get kind of kicked out",
              want: "even though if I'm on Railgate, I will still get kind of kicked out"),
        .init(heard: "from some of my machines, namely my cloud L box. Um, even though",
              want: "from some of my machines, namely my cloud labbox. Um, even though"),
        .init(heard: "and then I'm on Rail Gate in the the lab box there should be zero reason",
              want: "and then I'm on Railgate in the the labbox there should be zero reason"),
        .init(heard: "with Rail Gait at all.",
              want: "with Railgate at all."),
        .init(heard: "if we're both on rail gate the connection is super hard",
              want: "if we're both on Railgate the connection is super hard"),
        .init(heard: "about the saves and everything/run – tests. Go !",
              want: "about the saves and everything /run-tests. Go !"),
        .init(heard: "My kix on the latest session keeps crashing.",
              want: "My qix on the latest session keeps crashing."),
        .init(heard: "and our XLA QMS, stuff like Dubang and um double",
              want: "and our Exaline QMS, stuff like DubLang and um double"),
        .init(heard: "go on the web, use for slash JIV chiv to go look at some like branding ideas.",
              want: "go on the web, use /jiv Jiv to go look at some like branding ideas."),
        .init(heard: "There should be XALine space, something like XLine labs, but XALine labs is tap boarding.",
              want: "There should be Exaline space, something like Exaline labs, but Exaline labs is tap boarding."),
        .init(heard: "do some pretty good research on this for Sash run tests and just give me back",
              want: "do some pretty good research on this /run-tests and just give me back"),
        .init(heard: "I wanted to make a change to the six mobile app map so that I can see",
              want: "I wanted to make a change to the qix mobile app map so that I can see"),
        .init(heard: "I want to resume sessions from my Lapbox, I want to resume sessions",
              want: "I want to resume sessions from my labbox, I want to resume sessions"),
        .init(heard: "for the words I use a lot, like quiche, J I V and like the skills",
              want: "for the words I use a lot, like qix, Jiv and like the skills"),
        .init(heard: "and all the exalean stuff so that so the velorum model",
              want: "and all the Exaline stuff so that so the Velorum model"),
        .init(heard: "sometimes like I'll say forward slash Jive and it doesn't pick up",
              want: "sometimes like I'll say /jiv and it doesn't pick up"),
        .init(heard: "useful enough with both the postgrass database and the actual breath backend.",
              want: "useful enough with both the Postgres database and the actual breath backend."),
        .init(heard: "every single piece of context from XA Tree, the repo from the vendor",
              want: "every single piece of context from ExaTree, the repo from the vendor"),
        .init(heard: "I want you to make basically XATree uh a service of um Ultra",
              want: "I want you to make basically ExaTree uh a service of um Ultra"),
        .init(heard: "like Ultra Star XATE or whatever",
              want: "like Ultra Star ExaTree or whatever"),
        .init(heard: "Is there like an admin portal in the Pal Star that, you know,",
              want: "Is there like an admin portal in the Opalstar that, you know,"),
        .init(heard: "for everyone who has SSO signed into XLINE? Um, if we",
              want: "for everyone who has SSO signed into Exaline? Um, if we"),
        .init(heard: "So uh when we ported over the XATree stuff, did we write it in Rust",
              want: "So uh when we ported over the ExaTree stuff, did we write it in Rust"),
        .init(heard: "Hello Mr. Skyforge.",
              want: "Hello Mr. SkyForge."),
        .init(heard: "and then in the palstar, like, no, you know,",
              want: "and then in the Opalstar, like, no, you know,"),
        .init(heard: "a bunch of dynamic API endpoints for Palstar without editing the code,",
              want: "a bunch of dynamic API endpoints for Opalstar without editing the code,"),
        .init(heard: "every single piece of context from Exatree and the vendor",
              want: "every single piece of context from ExaTree and the vendor"),
        .init(heard: "MINIDB THING RIGHT NOW",
              want: "MiniDB THING RIGHT NOW"),
        .init(heard: "we should have Jive in there and I want to be able to",
              want: "we should have Jiv in there and I want to be able to", miss: true),
        .init(heard: "Look at the work, look on feeds or wherever Alex put it,",
              want: "Look at the work, look on Feedz or wherever Alex put it,", miss: true),
        .init(heard: "we nuke the feeds specific um like groups and departments",
              want: "we nuke the Feedz specific um like groups and departments", miss: true),
        .init(heard: "Now there's been a bunch of six sessions crashing.",
              want: "Now there's been a bunch of qix sessions crashing.", miss: true),
        .init(heard: "Can you pull the latest changes um from the GitHub report? repo in the Granite Org that Alex shared about um Granite mobile.", want: "Can you pull the latest changes um from the GitHub report? repo in the Granite Org that Alex shared about um Granite mobile."),
        .init(heard: "see what what we would need for changes and how far we got with it and coordinate over features with calling.", want: "see what what we would need for changes and how far we got with it and coordinate over features with calling."),
        .init(heard: "Okay, so overall the video was good, but it's much too long.", want: "Okay, so overall the video was good, but it's much too long."),
        .init(heard: "Also every single bike that was in that video was floating instead of being on the road and zero wheels were spinning.", want: "Also every single bike that was in that video was floating instead of being on the road and zero wheels were spinning."),
        .init(heard: "at the work that Alex was doing uh for the um Project Heron advanced renders where he had them really pretty.", want: "at the work that Alex was doing uh for the um Project Heron advanced renders where he had them really pretty."),
        .init(heard: "Um they're Road Lines Yeah the road was super", want: "Um they're Road Lines Yeah the road was super"),
        .init(heard: "Make that a memo nap node.", want: "Make that a memo nap node."),
        .init(heard: "Can you save nap memo for this to always use est time when talking to me about stuff ?", want: "Can you save nap memo for this to always use est time when talking to me about stuff ?"),
        .init(heard: "Can you look up if the Zephra hosting EC two instance is still online and how much it's costing us per hour.", want: "Can you look up if the Zephra hosting EC two instance is still online and how much it's costing us per hour."),
        .init(heard: "and whatever is mango and that mango is obviously powered by um", want: "and whatever is mango and that mango is obviously powered by um"),
        .init(heard: "We got Oath to their um like boards, like not their boards, but their spaces", want: "We got Oath to their um like boards, like not their boards, but their spaces"),
        .init(heard: "Um I just tried to do table scroll sideways swipe on one of the conversations", want: "Um I just tried to do table scroll sideways swipe on one of the conversations"),
        .init(heard: "Can you fix it? All of the side swiping on table should work and then push a U version.", want: "Can you fix it? All of the side swiping on table should work and then push a U version."),
        .init(heard: "which is kind of the main reason that I went away from my old remote terminal on the phone app.", want: "which is kind of the main reason that I went away from my old remote terminal on the phone app."),
        .init(heard: "and then also change the global Sunday.example.com so the entire sitewide to use the 10 stack hot keys,", want: "and then also change the global Sunday.example.com so the entire sitewide to use the 10 stack hot keys,"),
        .init(heard: "Do one of Agent just for the command staff do one of Agent for adjust the stuff", want: "Do one of Agent just for the command staff do one of Agent for adjust the stuff"),
        .init(heard: "It's never crashed on me before.", want: "It's never crashed on me before."),
        .init(heard: "Can you make some images and like some concepts for both Rhyme and Sublimate and Sundog", want: "Can you make some images and like some concepts for both Rhyme and Sublimate and Sundog"),
        .init(heard: "saying dimorphos that success. We're fixing high lobomorph. Ground state is not terrible.", want: "saying dimorphos that success. We're fixing high lobomorph. Ground state is not terrible."),
        .init(heard: "get some Y C name exposed from this batch, like, yeah, we go.", want: "get some Y C name exposed from this batch, like, yeah, we go."),
        .init(heard: "Change the qix remote mobile app so I can set my default model", want: "Change the qix remote mobile app so I can set my default model"),
        .init(heard: "Also why is it max 16 headless sessions ????? Why is that a limitation !!!", want: "Also why is it max 16 headless sessions ????? Why is that a limitation !!!"),
        .init(heard: "Restart the thread hubs everywhere !! I want unlimited connections !", want: "Restart the thread hubs everywhere !! I want unlimited connections !"),
        .init(heard: "I want to make some changes to Opal Star that basically make it act as more of a platform for Confick-based DB changes.", want: "I want to make some changes to Opal Star that basically make it act as more of a platform for Confick-based DB changes."),
        .init(heard: "all of the interactions within it are completely convict-based.", want: "all of the interactions within it are completely convict-based."),
        .init(heard: "the native back in solution that we're using, um, what's it called? Tori. Yeah, Tori, whatever.", want: "the native back in solution that we're using, um, what's it called? Tori. Yeah, Tori, whatever."),
        .init(heard: "look at how we did in granite, the modular attachment for the flex spots, like where we built it in a separate beepot,", want: "look at how we did in granite, the modular attachment for the flex spots, like where we built it in a separate beepot,"),
        .init(heard: "In TBX if I um like if it sees that I am talking to people in the meeting,", want: "In TBX if I um like if it sees that I am talking to people in the meeting,"),
        .init(heard: "and it got their mango stuff, can I just", want: "and it got their mango stuff, can I just"),
        .init(heard: "Alex shared this and then I should give them a meeting to the link uh or a link to the meeting the in TBX", want: "Alex shared this and then I should give them a meeting to the link uh or a link to the meeting the in TBX"),
        .init(heard: "Cloud, can you text Alex a summary of the movie Fantastic Beasts about the Harry Potter World and please clue him in.", want: "Cloud, can you text Alex a summary of the movie Fantastic Beasts about the Harry Potter World and please clue him in."),
        .init(heard: "Actually don't text him. Can you use the send iMessage skill? Thank you.", want: "Actually don't text him. Can you use the send iMessage skill? Thank you."),
        .init(heard: "Can you also iMessage it? Thank you.", want: "Can you also iMessage it? Thank you."),
        .init(heard: "I have to turn off flu to to get my phone to pick up voice from here instead of from like my headphones.", want: "I have to turn off flu to to get my phone to pick up voice from here instead of from like my headphones."),
        .init(heard: "Okay, your model is back online. Please continue. Do not stop until it's done.", want: "Okay, your model is back online. Please continue. Do not stop until it's done."),
        .init(heard: "How's it going? Yeah, zero to one hundred progress checking.", want: "How's it going? Yeah, zero to one hundred progress checking."),
        .init(heard: "Okay, cool. Can you boot it up again for another twelve hours, please? Ping me when it's spec online.", want: "Okay, cool. Can you boot it up again for another twelve hours, please? Ping me when it's spec online."),
        .init(heard: "Go ahead and and book it and submit it and then do the hotel.", want: "Go ahead and and book it and submit it and then do the hotel."),
        .init(heard: "get all of the flight info and hotel info and then go on granite use", want: "get all of the flight info and hotel info and then go on granite use"),
        .init(heard: "for um going on Travelo, which is our travel website,", want: "for um going on Travelo, which is our travel website,"),
        .init(heard: "So it makes the roads nicer. Also the place where the project is itself looks really good now,", want: "So it makes the roads nicer. Also the place where the project is itself looks really good now,"),
        .init(heard: "So the idea should be like physical two sim like atoms of pixels or like zero to one", want: "So the idea should be like physical two sim like atoms of pixels or like zero to one"),
        .init(heard: "We need to make the OpalStar, API and backend, adaptable enough", want: "We need to make the OpalStar, API and backend, adaptable enough"),
        .init(heard: "that I can link to a source, like a CDN or like a just a QRL that's serving that Module Federated piece.", want: "that I can link to a source, like a CDN or like a just a QRL that's serving that Module Federated piece."),
        .init(heard: "Get this info from Mango. Um Mango has the um newest data on departments and roles and people.", want: "Get this info from Mango. Um Mango has the um newest data on departments and roles and people."),
        .init(heard: "just make um me and Alex and Sam the only super admins I can do that.", want: "just make um me and Alex and Sam the only super admins I can do that."),
        .init(heard: "Wait, I thought Fantastic Beast was in Paris. Which one which one of the Harry Potter movies was in Paris?", want: "Wait, I thought Fantastic Beast was in Paris. Which one which one of the Harry Potter movies was in Paris?"),
    ]
}
