// MindoraEngineService: the helper process that will run local models.
// launchd starts it when Mindora.app first messages it, and again after it
// exits or crashes. Its logic lives in the MindoraEngine package target.
import MindoraEngine

EngineXPCHost.run()
