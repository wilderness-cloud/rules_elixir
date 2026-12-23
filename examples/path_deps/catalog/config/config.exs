import Config

# Read at compile time (Catalog.currency/0). Only when catalog is the project
# being built: storefront, which uses it as a path dep, sets its own.
config :catalog, currency: "GBP"
