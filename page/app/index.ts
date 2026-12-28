// cn-torvm: the launcher group of the stack's own app. Inline, so its tile
// sits at the launcher's top level next to Terminal and Settings. It is the
// only group besides the page's own: upstream's catalogue (other browsers,
// games, servers) is left out on purpose.
import { defineGroup } from "../types.ts";
import tor from "./tor.ts";

export default defineGroup({ id: "tor", title: "Tor", desc: "Tor Browser on this VM's Tor-only network", inline: true }, [tor]);
