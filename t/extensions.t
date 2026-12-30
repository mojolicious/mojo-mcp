use Mojo::Base -strict, -signatures;

use Test::More;

use Mojolicious::Lite;
use Test::Mojo;
use MCP::Client;
use MCP::Constants qw(INSUFFICIENT_SCOPE INTERNAL_ERROR INVALID_PARAMS METHOD_NOT_FOUND);
use MCP::Exception;
use MCP::Server;
use Mojo::File qw(tempdir);
use Mojo::Promise;
use Scalar::Util qw(weaken);

package MyApp::Extension {
  use Mojo::Base 'MCP::Server::Extension', -signatures;

  has greeting => 'Hello';

  sub register ($self) {
    my $server = $self->server;
    $server->extensions->{'com.example/test'} = {greeting => $self->greeting};
    $server->tool(name => 'greet', code => sub ($tool, $args) { $self->greeting });
    $server->add_method(
      'com.example/greet' => sub ($server, $params, $context) {
        MCP::Exception->throw_error(-32602, 'Missing name') unless defined $params->{name};
        return {text => join ' ', $self->greeting, $params->{name}};
      }
    );
  }
}

package MyApp::Incomplete {
  use Mojo::Base 'MCP::Server::Extension';
}

package MyApp::NoExtension {
  use Mojo::Base -base;
}

my $server    = MCP::Server->new;
my $extension = $server->extension('MyApp::Extension', greeting => 'Hi');
$server->log->level('fatal');
$server->add_method('com.example/hints' => sub (@) { {cacheScope => 'public', ttlMs => 5000} });
$server->add_method('com.example/die'   => sub (@) { die 'Secret' });
$server->add_method('com.example/empty' => sub (@) {return});
$server->add_method('com.example/hang'  => sub (@) { Mojo::Promise->new });
$server->add_method('com.example/text'  => sub (@) {'Text'});
$server->add_method(
  'com.example/async' => sub ($server, $params, $context) {
    return Mojo::Promise->timer(0.01)->then(sub {
      MCP::Exception->throw_error(-1, 'Rejected') if $params->{fail};
      $context->notify_progress(1, 2, 'half');
      return {done => 1};
    });
  }
);
$server->add_method(
  'com.example/scopes' => sub ($server, $params, $context) {
    $context->require_scope('mcp:read', 'mcp:write');
    return {tools => [map { $_->name } @{$server->primitives('tools', $context)}]};
  }
);

any '/mcp' => $server->to_action({
  auth => sub ($c) {
    return {scopes => [split / /, $c->req->headers->header('X-Scopes') // '']};
  }
});

my $t      = Test::Mojo->new;
my $client = MCP::Client->new(ua => $t->ua, url => '/mcp');

subtest 'Custom extension' => sub {
  isa_ok $extension, 'MyApp::Extension', 'right class';
  is $extension->server, $server, 'right server';
  is_deeply $client->discover->{capabilities}{extensions}, {'com.example/test' => {greeting => 'Hi'}}, 'advertised';
  is $client->call_tool('greet')->{content}[0]{text},                 'Hi',      'tool of the extension';
  is $client->request('com.example/greet', {name => 'Perl'})->{text}, 'Hi Perl', 'method of the extension';
};

subtest 'Names' => sub {
  my $server = MCP::Server->new;
  isa_ok $server->extension('Apps'),                           'MCP::Server::Extension::Apps',   'short name';
  isa_ok $server->extension('MCP::Server::Extension::Skills'), 'MCP::Server::Extension::Skills', 'full name';

  for my $name ('Missing', 'MyApp::Missing', 'MyApp::NoExtension', '') {
    eval { $server->extension($name) };
    like $@, qr/^Extension "$name" missing, maybe you need to install it\? at \Q@{[__FILE__]}\E/, 'right error';
  }
  eval { $server->extension('MyApp::Incomplete') };
  like $@, qr/^Method "register" not implemented by subclass/, 'right error';

  my $dir = tempdir;
  $dir->child('BrokenExtension.pm')->spew("package BrokenExtension;\nuse strict;\n\$foo = 1;\n1;\n");
  local @INC = ("$dir", @INC);
  eval { $server->extension('BrokenExtension') };
  like $@, qr/Global symbol "\$foo"/, 'syntax errors are not hidden';
};

subtest 'Methods' => sub {
  my $result = $client->request('com.example/hints');
  is $result->{cacheScope}, 'public',   'cache scope';
  is $result->{ttlMs},      5000,       'cache ttl';
  is $result->{resultType}, 'complete', 'result type';

  is $client->request('com.example/empty')->{resultType}, 'complete', 'empty result';

  eval { $client->request('com.example/hang', {}, {timeout => 0.1}) };
  like $@, qr/^Request timeout/, 'timeout';

  my @progress;
  $result = $client->request('com.example/async', {}, {progress => sub (@args) { push @progress, \@args }});
  is $result->{done}, 1, 'asynchronous';
  is_deeply \@progress, [[1, 2, 'half']], 'progress';

  my $error = sub (@args) {
    eval { $client->request(@args) };
    return [$@->code, $@->message];
  };
  is_deeply $error->('com.example/greet'), [INVALID_PARAMS, 'Missing name'],   'exception';
  is_deeply $error->('com.example/die'),   [INTERNAL_ERROR, 'Internal error'], 'nothing is leaked';
  is_deeply $error->('com.example/text'),  [INTERNAL_ERROR, 'Internal error'], 'not a hash reference';
  is_deeply $error->('com.example/async', {fail => 1}), [-1, 'Rejected'], 'exception in a promise';
  is_deeply $error->('com.example/missing'), [METHOD_NOT_FOUND, "Method 'com.example/missing' not found"],
    'unknown method';

  for my $name (qw(com.example/greet server/discover tools/call tools/list)) {
    eval {
      $server->add_method($name => sub { });
    };
    like $@, qr/^Method "$name" already exists at \Q@{[__FILE__]}\E/, 'right error';
  }
  is $client->request('com.example/greet', {name => 'Perl'})->{text}, 'Hi Perl', 'nothing was replaced';
};

subtest 'Scopes and events' => sub {
  my ($status, $challenge);
  $t->ua->once(
    start => sub ($ua, $tx) {
      $tx->on(
        finish => sub ($tx) {
          ($status, $challenge) = ($tx->res->code, $tx->res->headers->header('WWW-Authenticate'));
        }
      );
    }
  );
  $client->transport->headers({'X-Scopes' => 'mcp:read'});
  eval { $client->request('com.example/scopes') };
  is $@->code, INSUFFICIENT_SCOPE, 'right error';
  is $status,  403,                'right status';
  like $challenge, qr/error="insufficient_scope", scope="mcp:read mcp:write"/, 'right challenge';

  $client->transport->headers({'X-Scopes' => 'mcp:read mcp:write'});
  is_deeply $client->request('com.example/scopes')->{tools}, ['greet'], 'registered tools';
  my $cb = $server->on(tools => sub ($server, $tools, $context) { @$tools = () });
  is_deeply $client->request('com.example/scopes')->{tools}, [], 'changed by the event';
  $server->unsubscribe(tools => $cb);
};

subtest 'Copies' => sub {
  my $server = MCP::Server->new;
  $server->tool(name => 'tool');
  $server->prompt(name => 'prompt');
  $server->resource(name => 'resource');
  $server->resource_template(name => 'template');

  my $context = MCP::Server::Context->new;
  for my $kind (qw(prompts resource_templates resources tools)) {
    my $original = $server->$kind->[0];
    my $name     = $original->name;
    $server->primitives($kind, $context)->[0]->name('changed')->scopes(['mcp:foo']);
    is $original->name, $name, "$name has not been changed";
    is_deeply $original->scopes, [], 'no scopes';
    is $server->primitives($kind, $context)->[0]->name, $name, 'next caller gets the original values';
  }
};

subtest 'Memory' => sub {
  my $server = MCP::Server->new;
  $server->extension($_) for qw(Apps Skills MyApp::Extension);
  weaken $server;
  is $server, undef, 'no leaks';
};

done_testing;
