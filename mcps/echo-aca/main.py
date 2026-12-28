from fastmcp import FastMCP

mcp = FastMCP()


@mcp.tool
def echo(message: str) -> str:
    """Return the message sent by the client."""
    return message