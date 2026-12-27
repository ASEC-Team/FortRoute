# FortRoute

**FortRoute** is a secure networking framework for Roblox, with an Express-like API: declare a route, chain the protections it needs, and connect your handler.

This project is currently in **Beta**. Please reach out to report bugs, request features or collaborate.

**[Documentation](https://asec-team.github.io/FortRoute/)** | **[Download](https://github.com/ASEC-Team/FortRoute/releases/latest)** | **[Changelog](https://asec-team.github.io/FortRoute/Changelog/)** | **[DevForum](https://devforum.roblox.com/t/fortroute-secure-express-like-networking-middlewares-rate-limits-schemas-and-more-intelligent-networking-pipelines/5051447)**

---

## Highlights
* **Security built in:** Rate limits, cooldowns, size and depth limits, argument checks and `nan` / `inf` checks run before your handler. Every refused call tells you who, where, why and how serious it is.
* **Small calls:** With a PackIt schema, a position and a small number take **14 bytes**, instead of about 35 in a plain `RemoteEvent`.
* **Middlewares:** One middleware on `Market/*` covers every route under it, including the ones you add later.
* **Every kind of call:** Events, unreliable events, requests with replies, and messages between servers, all with the same API.
* **Batching and throttling:** Send many calls as one, or call every frame and send only the newest value.
* **Circuit breakers:** Stop calling what is failing, and try again automatically.

The checks have a cost: libraries that skip them use less CPU time per call. See [Performance](https://asec-team.github.io/FortRoute/Performance/) for the measurements.

## Example
On the server:

```luau
local FortRoute = require(game.ReplicatedStorage.FortRoute)
FortRoute.replicateStatus().autoConnect()

FortRoute.route("Market/Purchase", "AsyncResponse")
    :ServerSchema("PurchaseOrder") -- A PackIt schema: only valid orders get through
    :RateLimit(20, 60)             -- 20 purchases per minute
    :Debounce()                    -- One at a time: no double purchases
    :Connect(function(req, order)
        print(req.Player.Name, "buys", order.Quantity, order.ItemId)
        return req:Reply(order.ItemId)
    end)
```

On the client:

```luau
local res, itemId = FortRoute.route("Market/Purchase"):Call({ ItemId = "Sword", Quantity = 1 })
```

The [full example](https://asec-team.github.io/FortRoute/#getting-started) includes the schema, a middleware, and how to handle refused calls.

## Installation
Download `FortRoute.rbxm` from the [latest release](https://github.com/ASEC-Team/FortRoute/releases/latest) and put it in `ReplicatedStorage`.

To use schemas, add **[PackIt](https://github.com/ASEC-Team/PackIt)** next to it. FortRoute `Release-1` needs PackIt [`Release-7`](https://github.com/ASEC-Team/PackIt/releases/tag/Release-7): older versions do not work.

## Works With PackIt
**[PackIt](https://github.com/ASEC-Team/PackIt)** is our schema serializer, for DataStores and networking. Use the same kind of schema to save your data and to protect your routes.

---

More products at [ASEC Team](https://asec-team.github.io/). Includes modified copies of other open source projects, see the [third-party notices](THIRD_PARTY_NOTICES.md).
