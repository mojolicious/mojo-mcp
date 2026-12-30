use Mojo::Base -strict;

use Test::More;

BEGIN {
  plan skip_all => 'set TEST_STDIO to enable this test (developer only!)' unless $ENV{TEST_STDIO} || $ENV{TEST_ALL};
}

use MCP::Constants qw(INTERNAL_ERROR INVALID_PARAMS META_LOG_LEVEL META_SERVER_INFO META_SUBSCRIPTION_ID),
  qw(METHOD_NOT_FOUND PARSE_ERROR PROTOCOL_VERSION UNSUPPORTED_PROTOCOL_VERSION);
use Mojo::File qw(curfile);
use Mojo::JSON qw(false true);
use lib curfile->dirname->child('lib')->to_string;
use MCPStdioTest;

my $test = MCPStdioTest->new;
$test->run($^X, curfile->dirname->child('apps', 'stdio.pl')->to_string);

subtest 'Discovery' => sub {
  my $res = $test->request('server/discover', {});
  is $res->{jsonrpc}, '2.0', 'JSON-RPC version';
  is_deeply $res->{result}{supportedVersions}, [PROTOCOL_VERSION], 'supported versions';
  is_deeply $res->{result}{capabilities}{extensions}, {}, 'no extensions';
  is $res->{result}{capabilities}{tools}{listChanged},   true,         'tools listChanged';
  is $res->{result}{capabilities}{prompts},              undef,        'no prompts capability';
  is $res->{result}{capabilities}{resources}{subscribe}, true,         'resources subscribe';
  is $res->{result}{instructions},                       undef,        'no instructions';
  is $res->{result}{resultType},                         'complete',   'result type';
  is $res->{result}{cacheScope},                         'public',     'cache scope';
  is $res->{result}{ttlMs},                              0,            'cache ttl';
  is $res->{result}{_meta}{+META_SERVER_INFO}{name},     'PerlServer', 'server name';
  is $res->{result}{_meta}{+META_SERVER_INFO}{version},  '1.0.0',      'server version';
};

subtest 'Unsupported protocol version' => sub {
  my $req = $test->client->build_request('tools/list', {});
  $req->{params}{_meta}{'io.modelcontextprotocol/protocolVersion'} = '2025-11-25';
  my $res = $test->send($req);
  is $res->{id},                     $req->{id},                   'request id';
  is $res->{error}{code},            UNSUPPORTED_PROTOCOL_VERSION, 'error code';
  is $res->{error}{data}{requested}, '2025-11-25',                 'requested version';
  is_deeply $res->{error}{data}{supported}, [PROTOCOL_VERSION], 'supported versions';
};

subtest 'Missing client capabilities' => sub {
  my $req = $test->client->build_request('tools/list', {});
  delete $req->{params}{_meta}{'io.modelcontextprotocol/clientCapabilities'};
  my $res = $test->send($req);
  is $res->{error}{code}, INVALID_PARAMS, 'error code';
};

subtest 'Unknown method' => sub {
  my $res = $test->request('ping', {});
  is $res->{error}{code}, METHOD_NOT_FOUND, 'error code';
};

subtest 'List tools' => sub {
  my $request = $test->send_request('tools/list', {});
  my $res     = $test->read_line;
  is $res->{id},                                  $request->{id},        'request id';
  is $res->{jsonrpc},                             '2.0',                 'JSON-RPC version';
  is $res->{result}{tools}[0]{name},              'echo',                'tool name';
  is $res->{result}{tools}[0]{description},       'Echo the input text', 'tool description';
  is $res->{result}{tools}[0]{inputSchema}{type}, 'object',              'input schema type';
  is $res->{result}{cacheScope},                  'private',             'cache scope';
  is $res->{result}{ttlMs},                       0,                     'cache ttl';

  # Already answered
  $test->notify('notifications/cancelled', {requestId => $request->{id}, reason => 'AbortError'});
};

subtest 'Tool call' => sub {
  my $res = $test->request('tools/call', {name => 'echo', arguments => {msg => 'hello mojo'}});
  is $res->{jsonrpc}, '2.0', 'JSON-RPC version';
  is_deeply $res->{result}{content}, [{text => 'Echo: hello mojo', type => 'text'}], 'tool call result';
  is $res->{result}{isError},    false,      'not an error';
  is $res->{result}{resultType}, 'complete', 'result type';
  is_deeply $res->{result}{_meta}{+META_SERVER_INFO}, {name => 'PerlServer', version => '1.0.0'}, 'server info';
};

subtest 'Unknown tool' => sub {
  my $res = $test->request('tools/call', {name => 'nope', arguments => {}});
  is $res->{error}{code},    INVALID_PARAMS,          'error code';
  is $res->{error}{message}, "Tool 'nope' not found", 'error message';
};

subtest 'Tool call (async)' => sub {
  my $res = $test->request('tools/call', {name => 'echo_async', arguments => {msg => 'hello mojo'}});
  is $res->{jsonrpc}, '2.0', 'JSON-RPC version';
  is_deeply $res->{result}{content}, [{text => 'Echo (async): hello mojo', type => 'text'}], 'tool call result';
};

subtest 'Unicode' => sub {
  my $res = $test->request('tools/call', {name => 'echo', arguments => {msg => 'i ♥ mcp'}});
  is $res->{jsonrpc}, '2.0', 'JSON-RPC version';
  is_deeply $res->{result}{content}, [{text => 'Echo: i ♥ mcp', type => 'text'}], 'tool call result';
};

subtest 'Tool call (log level not requested)' => sub {
  my $res = $test->request('tools/call', {name => 'echo_log', arguments => {msg => 'hi'}});
  is_deeply $res->{result}{content}, [{text => 'Echo: hi', type => 'text'}], 'tool call result';
};

subtest 'Tool call (with notification)' => sub {
  $test->send_request('tools/call',
    {name => 'echo_log', arguments => {msg => 'hi'}, _meta => {META_LOG_LEVEL() => 'info'}});
  my $notif = $test->read_line;
  is $notif->{jsonrpc},       '2.0',                   'JSON-RPC version';
  is $notif->{id},            undef,                   'no request id';
  is $notif->{method},        'notifications/message', 'notification method';
  is $notif->{params}{level}, 'info',                  'notification level';
  is $notif->{params}{data},  'hi',                    'notification payload';
  my $res = $test->read_line;
  is $res->{jsonrpc}, '2.0', 'JSON-RPC version';
  is_deeply $res->{result}{content}, [{text => 'Echo: hi', type => 'text'}], 'tool call result';
};

my $listen;
subtest 'Subscription' => sub {
  $listen = $test->send_request('subscriptions/listen',
    {notifications => {promptsListChanged => true, toolsListChanged => true}});
  my $ack = $test->read_line;
  is $ack->{jsonrpc},                              '2.0',                                      'JSON-RPC version';
  is $ack->{method},                               'notifications/subscriptions/acknowledged', 'notification method';
  is $ack->{params}{_meta}{+META_SUBSCRIPTION_ID}, $listen->{id},                              'subscription id';
  is_deeply $ack->{params}{notifications}, {promptsListChanged => true, toolsListChanged => true}, 'honoured filter';

  $test->send_request('tools/call', {name => 'reload', arguments => {}});
  my $notif = $test->read_line;
  is $notif->{id},                                   undef,                              'no request id';
  is $notif->{method},                               'notifications/tools/list_changed', 'notification method';
  is $notif->{params}{_meta}{+META_SUBSCRIPTION_ID}, $listen->{id},                      'subscription id';
  my $res = $test->read_line;
  is_deeply $res->{result}{content}, [{text => 'reloaded', type => 'text'}], 'tool call result';
};

subtest 'Subscription (cancelled)' => sub {
  $test->notify('notifications/cancelled', {requestId => $listen->{id}});
  my $res = $test->request('tools/call', {name => 'reload', arguments => {}});
  is_deeply $res->{result}{content}, [{text => 'reloaded', type => 'text'}], 'tool call result';
};

subtest 'Tool call (with progress)' => sub {
  $test->send_request('tools/call',
    {name => 'echo_progress', arguments => {msg => 'hi'}, _meta => {progressToken => 'p1'}});
  my $notif = $test->read_line;
  is $notif->{jsonrpc},               '2.0',                    'JSON-RPC version';
  is $notif->{id},                    undef,                    'no request id';
  is $notif->{method},                'notifications/progress', 'notification method';
  is $notif->{params}{progressToken}, 'p1',                     'progress token echoed';
  is $notif->{params}{progress},      0.5,                      'progress value';
  is $notif->{params}{total},         1,                        'total value';
  is $notif->{params}{message},       'half',                   'progress message';
  my $res = $test->read_line;
  is $res->{jsonrpc}, '2.0', 'JSON-RPC version';
  is_deeply $res->{result}{content}, [{text => 'Echo: hi', type => 'text'}], 'tool call result';
};

subtest 'Scoped tool (no scope enforcement over stdio)' => sub {
  my $res = $test->request('tools/call', {name => 'echo_scoped', arguments => {msg => 'hi'}});
  is $res->{jsonrpc}, '2.0', 'JSON-RPC version';
  is_deeply $res->{result}{content}, [{text => 'Echo: hi', type => 'text'}], 'tool call result';
};

subtest 'Tool call (CRLF line endings)' => sub {
  my $request = $test->client->build_request('tools/call', {name => 'echo', arguments => {msg => 'hello mojo'}});
  my $res     = $test->write($request, "\r\n")->read_line;
  is $res->{jsonrpc}, '2.0', 'JSON-RPC version';
  is_deeply $res->{result}{content}, [{text => 'Echo: hello mojo', type => 'text'}], 'tool call result';
};

subtest 'Tool call (exception)' => sub {
  my $res = $test->request('tools/call', {name => 'boom', arguments => {}});
  is $res->{jsonrpc},        '2.0',            'JSON-RPC version';
  is $res->{error}{code},    INTERNAL_ERROR,   'internal error';
  is $res->{error}{message}, 'Internal error', 'error message';
  unlike $res->{error}{message}, qr/kaboom/, 'exception is not leaked';

  $res = $test->request('tools/call', {name => 'echo', arguments => {msg => 'hi'}});
  is_deeply $res->{result}{content}, [{text => 'Echo: hi', type => 'text'}], 'server survived';
};

subtest 'Subscription (resource updated)' => sub {
  my $listen
    = $test->send_request('subscriptions/listen', {notifications => {resourceSubscriptions => ['file:///report']}});
  is_deeply $test->read_line->{params}{notifications}, {resourceSubscriptions => ['file:///report']}, 'honoured filter';

  $test->send_request('tools/call', {name => 'reload', arguments => {}});
  my $notif = $test->read_line;
  is $notif->{method},                               'notifications/resources/updated', 'notification method';
  is $notif->{params}{uri},                          'file:///report',                  'resource URI';
  is $notif->{params}{_meta}{+META_SUBSCRIPTION_ID}, $listen->{id},                     'subscription id';
  is $test->read_line->{result}{content}[0]{text},   'reloaded',                        'tool call result';
};

subtest 'Malformed requests' => sub {
  is $test->write_raw("not json\n")->read_line->{error}{code}, PARSE_ERROR, 'not JSON';
  is $test->send([])->{error}{code},                           PARSE_ERROR, 'not an object';
  $test->write_raw("\n")->notify('notifications/cancelled', {});
  is $test->request('tools/call', {name => 'echo', arguments => {msg => 'hi'}})->{result}{content}[0]{text},
    'Echo: hi', 'empty lines and incomplete notifications are ignored';
};

subtest 'Notifications do not enable the legacy fallback' => sub {
  $test->notify('notifications/foo', {});
  is $test->request('tools/call', {name => 'version'})->{result}{content}[0]{text}, PROTOCOL_VERSION, 'right version';
};

subtest 'Waiting for a promise in a tool' => sub {
  is $test->request('tools/call', {name => 'wait'})->{result}{content}[0]{text}, 'settled', 'tool can block';
};

SKIP: {
  skip 'Promises block on Windows', 2 if $^O eq 'MSWin32';

  subtest 'Concurrent requests' => sub {
    my $async = $test->client->build_request('tools/call', {name => 'echo_async', arguments => {msg => 'slow'}});
    my $sync  = $test->client->build_request('tools/call', {name => 'echo',       arguments => {msg => 'fast'}});
    $test->write($async);
    is $test->send($sync)->{id}, $sync->{id},  'fast response first';
    is $test->read_line->{id},   $async->{id}, 'slow response second';
  };

  subtest 'Cancellation' => sub {
    my $request = $test->client->build_request('tools/call', {name => 'forever'});
    $test->write($request);
    is $test->request('tools/call', {name => 'cancelled'})->{result}{content}[0]{text}, 0, 'still running';
    $test->notify('notifications/cancelled', {requestId => $request->{id}});
    is $test->request('tools/call', {name => 'cancelled'})->{result}{content}[0]{text}, 1,
      'cancelled without a response';
  };
}

subtest 'Results after the end of input' => sub {
  $test->send_request('tools/call', {name => 'echo_async', arguments => {msg => 'last words'}});
  ok $test->stop, 'process stopped';
  like $test->output, qr/Echo \(async\): last words/, 'response has been delivered';
};

done_testing;
