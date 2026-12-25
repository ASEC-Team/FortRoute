--!strict
--!native

local this = {}

export type RouteType = "Event" | "Response" | "AsyncResponse" | "Unreliable" | "Global" -- "Global..": server to server (Router/Global)
export type IsolationOptions = {
	CircuitBreaker: boolean?,
	RateLimit: boolean?
}

export type BreakerOptions = {
	AdaptiveResetTime: boolean?,
	SuccessThreshold: number?,
	MaxRouteFailures: number?,
	MaxUserFailures: number?,
	MaxResetTimeout: number?,
	ResetTimeout: number?,
	MaxFailures: number?,
	RateWindow: number?,
	TripRate: number?
}

export type PromiseResponse = {
	andThen: (
		self: PromiseResponse,
		successHandler: (res: Response, ...any) -> ...any,
		failureHandler: ((err: any) -> ...any)?
	) -> PromiseResponse,

	catch: (
		self: PromiseResponse,
		failureHandler: (err: any) -> ...any
	) -> PromiseResponse,

	finally: (
		self: PromiseResponse,
		finallyHandler: (status: string) -> ...any
	) -> PromiseResponse,

	await: (self: PromiseResponse) -> (boolean, Response, ...any),
	cancel: (self: PromiseResponse) -> (),
}

type PLRS = {Player}|Player
type PBA = PLRS|true|any

export type RouteMethods = {
	MockCall: (self: Route, hd: (MockHandler|any)?, ...any?) -> (Response, ...any),
	MockCallAsync: (self: Route, hd: (MockHandler|any)?, ...any?) -> PromiseResponse,
	MockResponse: (self: Route, hd: (MockHandler|any)?, ...any?) -> Route,
	CallAsync: (self: Route, pba: PBA, ...any) -> PromiseResponse,
	Call: (self: Route, pba: PBA, ...any) -> (Response, ...any),
	ThrottleCall: (self: Route, subject: string, time: number, pba: PBA, ...any) -> Route,
	CallExceptAsync: (self: Route, plrs: PLRS, ...any) -> PromiseResponse,
	CallExcept: (self: Route, plrs: PLRS, ...any) -> (Response, ...any),
	ClientSchema: (self: Route, tag: string, options: SchemaOptions?) -> Route,
	ServerSchema: (self: Route, tag: string, options: SchemaOptions?) -> Route,
	Threshold: (self: Route, size: number, depth: number?) -> Route,
	CircuitBreaker: (self: Route, opt: BreakerOptions?) -> Route,
	Debounce: (self: Route, route: boolean?) -> Route,
	Batchable: (self: Route) -> Route,
	AllowUnsafe: (self: Route, opt: UnsafeOptions?) -> Route,
	Timeout: (self: Route, time: number) -> Route,
	RateLimit: (self: Route, rate: number, window: number?) -> Route,
	Cooldown: (self: Route, time: number, spam: boolean?) -> Route,
	Count: (self: Route, max: number) -> Route,
	Connect: (self: Route, func: MidFunction, options: MidOptions?) -> Route,
	Isolate: (self: Route, opt: IsolationOptions?) -> Route,
	Use: (self: Route, func: MidFunction, options: MidOptions?) -> Route,
	BlockUser: (self: Route, player: Player) -> Route,
	UnblockUser: (self: Route, player: Player) -> Route,
}

export type RequestMethods = {
	Flag: (self: Request, reason: string, level: number) -> Request,
	Drop: (self: Request, reason: string?, level: number?) -> Request,
	Fail: (self: Request, reason: string?, level: number?) -> Request,
	SetStatus: (self: Request, status: any?) -> Request,
	Reply: (self: Request, ...any) -> Request,
	Block: (self: Request, reason: string?, level: number?) -> Request,
	BlockPath: (self: Request, path: string, reason: string?, level: number?) -> Request,
}

export type Route = typeof(setmetatable({} :: RouteProto, {} :: { __index: RouteMethods }))
export type Request = typeof(setmetatable({} :: RequestProto, {} :: { __index: RequestMethods }))
export type Response = typeof(setmetatable({} :: ResponseProto, {} :: { __index: {} }))

-- A route seen through the types of its data, see FortRoute.typed(). T: what the call carries, R: what the reply does.
-- One type per direction, since the server says who to call: ToServer is called by clients, ToClient by the server
type TypedMethods<T, Self> = {
	Connect: (self: Self, func: (req: Request, data: T, ...any) -> ...any, options: MidOptions?) -> Self,
	Use: (self: Self, func: (req: Request, data: T, ...any) -> ...any, options: MidOptions?) -> Self,
	BlockUser: (self: Self, player: Player) -> Self,
	UnblockUser: (self: Self, player: Player) -> Self,
	OnCircuitFailure: Signal<FailureData>,
	OnCircuitChanged: Signal<CircuitData>,
	OnPlayerFlagged: Signal<FlagData>,
}

export type ToServer<T, R = any> = TypedMethods<T, any> & {
	Call: (self: any, data: T, ...any) -> (Response, R, ...any),
	CallAsync: (self: any, data: T, ...any) -> PromiseResponse,
	ThrottleCall: (self: any, subject: string, time: number, data: T, ...any) -> any,
}

export type ToClient<T, R = any> = TypedMethods<T, any> & {
	Call: (self: any, players: PLRS | true, data: T, ...any) -> (Response, R, ...any),
	CallAsync: (self: any, player: Player, data: T, ...any) -> PromiseResponse,
	CallExcept: (self: any, players: PLRS, data: T, ...any) -> (Response, R, ...any),
	CallExceptAsync: (self: any, players: PLRS, data: T, ...any) -> PromiseResponse,
	ThrottleCall: (self: any, subject: string, time: number, players: PLRS | true, data: T, ...any) -> any,
}

export type MockHandler = (data: any, ...any) -> ...any

export type MidFunction = (req: Request, ...any) -> ()
export type MidsPipeline = (() -> { Middleware })
export type MidOptions = {
	OptionalArgs: boolean?
}

export type Middleware = {
	func: MidFunction,
	opt: MidOptions,
	s: string,
	l: number,
	n: string?,
	a: number,
	v: boolean
}

export type Policy = {
	_brkmaxresettime: number?,
	_brksuccthresh: number?,
	_brkadapttime: boolean?,
	_brkumaxfails: number?,
	_brkgmaxfails: number?,
	_brkresettime: number?,
	_brkgtriprate: number?,
	_brkmaxfails: number?,
	_brkwindow: number?,
	_brkuse: boolean?,
	
	_statuscodes: boolean?,
	_thresdepth: number?,
	_ratewindow: number?,
	_aggregate: boolean?,
	_ratelimit: number?,
	_threshold: number?,
	_mocking: boolean?,
	_timeout: number?,
	_count: number?

} & { [string]: any? }

export type SchemaOptions = {
	SkipSanitize: boolean?,
	Variant: number?,
	Engine: number?,
	Mode: string?,
	
	Compress: {
		Type: Enum.CompressionAlgorithm,
		Threshold: number?,
		Level: number?
	}?
}

export type UnsafeOptions = {
	Inf: boolean?,
	NaN: boolean?
}

export type Connection = {
	Disconnect: (self: Connection) -> (),
}

export type Signal<T... = ...any> = {
	Connect: (self: Signal<T...>, fn: (T...) -> ()) -> Connection,
	Once: (self: Signal<T...>, fn: (T...) -> ()) -> Connection,
	DisconnectAll: (self: Signal<T...>) -> (),
	Fire: (self: Signal<T...>, T...) -> (),
	Wait: (self: Signal<T...>) -> T...,
}

type ResponseProto = {
	Success: boolean,
	Status: number,
	Took: number
}

export type FlagData = {
	LevelName: "CLEAN"|"MODERATE"|"CRITICAL"|"CUSTOM",
	Player: Player,
	Reason: string,
	Route: string,
	Level: number
}

export type CircuitState = "CLOSED"|"OPEN"|"HALF_OPEN"
export type CircuitData = {
	OldState: CircuitState,
	NewState: CircuitState,
	Player: Player?,
	Route: string
}

export type FailureData = {
	Player: Player,
	Route: string
}

export type RouteProto = {
	OnCircuitFailure: Signal<FailureData>,
	OnCircuitChanged: Signal<CircuitData>,
	OnPlayerFlagged: Signal<FlagData>,
}

export type RequestProto = {
	Next: (self: Request) -> ...any,
	Player: Player,
	Status: any
}

return this
