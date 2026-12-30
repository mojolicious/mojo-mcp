package MCP::Server;
use Mojo::Base 'MCP::Implementation', -signatures;

use Carp         qw(croak);
use Crypt::PRNG  qw(random_bytes);
use List::Util   qw(first min);
use Mojo::JSON   qw(encode_json false true);
use Mojo::Loader qw(load_class);
use Mojo::Log;
use MCP::Constants qw(INTERNAL_ERROR INVALID_PARAMS INVALID_REQUEST),
  qw(META_CLIENT_CAPABILITIES META_CLIENT_INFO META_LOG_LEVEL META_PROTOCOL_VERSION META_SERVER_INFO),
  qw(METHOD_NOT_FOUND MISSING_CLIENT_CAPABILITY PARSE_ERROR SUPPORTED_VERSIONS UNSUPPORTED_PROTOCOL_VERSION);
use MCP::Exception;
use MCP::Prompt;
use MCP::Resource;
use MCP::ResourceTemplate;
use MCP::Server::Legacy qw(is_legacy legacy_context legacy_result);
use MCP::Server::RequestState;
use MCP::Server::Subscription;
use MCP::Server::Transport::HTTP;
use MCP::Server::Transport::Stdio;
use MCP::Tool;
use Scalar::Util qw(blessed);

# Method to kind of primitive and result field
use constant LISTS => {
  'prompts/list'             => ['prompts',            'prompts'],
  'resources/list'           => ['resources',          'resources'],
  'resources/templates/list' => ['resource_templates', 'resourceTemplates'],
  'tools/list'               => ['tools',              'tools']
};

use constant METHODS => {
  'completion/complete'  => '_handle_complete',
  'prompts/get'          => '_handle_prompts_get',
  'resources/read'       => '_handle_resources_read',
  'server/discover'      => '_handle_discover',
  'subscriptions/listen' => '_handle_listen',
  'tools/call'           => '_handle_tools_call'
};

has cache_scope => 'public';
has cache_ttl   => 0;
has extensions  => sub { {} };
has 'instructions';
has log                => sub { Mojo::Log->new };
has name               => 'PerlServer';
has prompts            => sub { [] };
has resource_templates => sub { [] };
has resources          => sub { [] };
has state_secret       => sub { random_bytes(32) };
has state_timeout      => 300;
has subscriptions      => sub { [] };
has tools              => sub { [] };

sub add_method ($self, $name, $cb) {
  croak qq{Method "$name" already exists} if LISTS->{$name} || METHODS->{$name} || $self->{methods}{$name};
  $self->{methods}{$name} = $cb;
  return $self;
}

sub add_subscription ($self, $subscription) {
  push @{$self->subscriptions}, $subscription;
  $subscription->stream->($subscription->acknowledgement);
  return $self;
}

sub extension ($self, $name, %args) {
  my $class = first { _load_extension($_) } "MCP::Server::Extension::$name", $name;
  croak qq{Extension "$name" missing, maybe you need to install it?} unless $class;
  my $extension = $class->new(%args, server => $self);
  $extension->register;
  return $extension;
}

sub handle ($self, $request, $context) {
  my $id = ref $request eq 'HASH' && !ref $request->{id} ? $request->{id} : undef;

  my $response;
  return $self->_error($@, $id, $context) unless eval {
    _validate_request($request);
    if (defined $id) { $response = $self->_handle_request($request, $id, $context) }
    else             { $context->transport->handle_notification($request, $context) }
    1;
  };
  return $response;
}

sub notify_list_changed ($self, $kind) { return $self->_notify("notifications/$kind/list_changed") }

sub notify_resource_updated ($self, $uri) {
  return $self->_notify('notifications/resources/updated', {uri => $uri});
}

sub oauth_metadata ($self, %args) {
  my %scopes;
  for my $primitive (map {@$_} $self->tools, $self->prompts, $self->resources, $self->resource_templates) {
    $scopes{$_} = 1 for @{$primitive->scopes};
  }
  my $metadata = {%args};
  $metadata->{scopes_supported} //= [sort keys %scopes] if keys %scopes;
  return $metadata;
}

sub primitives ($self, $kind, $context) {
  my $primitives = [@{$self->$kind}];
  $self->emit($kind, $primitives, $context);
  return $primitives;
}

sub prompt ($self, %args) {
  my $prompt = MCP::Prompt->new(%args);
  push @{$self->prompts}, $prompt;
  return $prompt;
}

sub remove_subscription ($self, $subscription) {
  return $self->subscriptions([grep { $_ != $subscription } @{$self->subscriptions}]);
}

sub resource ($self, %args) {
  my $resource = MCP::Resource->new(%args);
  push @{$self->resources}, $resource;
  return $resource;
}

sub resource_template ($self, %args) {
  my $template = MCP::ResourceTemplate->new(%args);
  push @{$self->resource_templates}, $template;
  return $template;
}

sub to_action ($self, $options = {}) {
  my $http = MCP::Server::Transport::HTTP->new(server => $self, %$options);
  return sub ($c) {
    $self->{log} //= $c->app->log;
    $http->handle_request($c);
  };
}

sub to_stdio ($self) { return MCP::Server::Transport::Stdio->new(server => $self)->handle_requests }

sub tool ($self, %args) {
  my $tool = MCP::Tool->new(%args);
  push @{$self->tools}, $tool;
  return $tool;
}

sub _cache_hints ($ttl, $scope) { return {cacheScope => $scope, ttlMs => $ttl} }

sub _call_tool ($self, $tool, $args, $context) {
  my $name   = $tool->name;
  my $failed = sub ($err = 'Unknown error') {
    die $err if blessed $err && $err->isa('MCP::Exception');
    $self->log->error(qq{Tool "$name" failed: $err});
    return $tool->text_result("Tool '$name' failed", {is_error => 1});
  };

  my $result;
  return $failed->($@) unless eval { $result = $tool->call($args, $context); 1 };
  return blessed $result ? $result->catch($failed) : $result;
}

sub _dispatch ($self, $request, $id, $context) {
  my $method = $request->{method};
  my $params = $request->{params} // {};

  # Legacy
  my $version = $context->protocol_version;
  if (is_legacy($version)) {
    if (my $result = legacy_result($self, $method, $version, $self->_kinds)) { return $result }
    legacy_context($params, $context);
  }
  else { _prepare_context($params, $context) }

  if (my $list    = LISTS->{$method})          { return $self->_list(@$list, $context) }
  if (my $handler = METHODS->{$method})        { return $self->$handler($params, $id, $context) }
  if (my $cb      = $self->{methods}{$method}) { return scalar $self->$cb($params, $context) }
  _method_not_found($method);
}

sub _error ($self, $err, $id, $context) {
  unless (blessed $err && $err->isa('MCP::Exception')) {
    $self->log->error("MCP request failed: $err");
    $err = MCP::Exception->new('Internal error')->status(500);
  }

  $context->transport->handle_error($err, $context);
  my $error = {code => $err->code, message => $err->message};
  if (defined(my $data = $err->data)) { $error->{data} = $data }
  return {jsonrpc => '2.0', error => $error, defined $id ? (id => $id) : ()};
}

sub _find ($self, $kind, $field, $value, $context) {
  return first { $_->$field eq $value } @{$self->primitives($kind, $context)};
}

sub _handle_complete ($self, $params, $id, $context) {
  my ($ref, $argument, $extra) = map { ref $_ eq 'HASH' ? $_ : {} } @$params{qw(ref argument context)};
  my ($name, $value) = @$argument{qw(name value)};
  _invalid_params('Invalid completion argument') if grep { !defined $_ || ref $_ } $name, $value;

  my $type = $ref->{type} // '';
  my $primitive;
  if    ($type eq 'ref/prompt') { $primitive = $self->_find('prompts', 'name', $ref->{name} // '', $context) }
  elsif ($type eq 'ref/resource') {
    $primitive = $self->_find('resource_templates', 'uri_template', $ref->{uri} // '', $context);
  }
  _invalid_params('Completion reference not found') unless $primitive;
  $context->require_scope(@{$primitive->scopes});

  my $args = ref $extra->{arguments} eq 'HASH' ? $extra->{arguments} : {};
  return $primitive->complete($name, $value, $args, $context);
}

sub _handle_discover ($self, $params, $id, $context) {
  my $notify = $context->transport->can_notify;

  my $capabilities = {extensions => {%{$self->extensions}}};
  $capabilities->{$_}                   = {$notify ? (listChanged => true) : ()} for @{$self->_kinds};
  $capabilities->{resources}{subscribe} = true if $capabilities->{resources} && $notify;
  $capabilities->{completions}          = {}
    if (grep { keys %{$_->completions} } @{$self->prompts}, @{$self->resource_templates})
    || (grep { $self->has_subscribers($_) } qw(prompts resource_templates));

  my $result = {supportedVersions => SUPPORTED_VERSIONS, capabilities => $capabilities};
  if (defined(my $instructions = $self->instructions)) { $result->{instructions} = $instructions }
  return $result, _cache_hints($self->cache_ttl, $self->cache_scope);
}

sub _handle_listen ($self, $params, $id, $context) {
  _method_not_found('subscriptions/listen') unless $context->transport->can_notify;
  my $filter = $params->{notifications} // {};
  _invalid_params('Invalid notifications') unless ref $filter eq 'HASH';

  # Updates would reveal resources the caller is not allowed to read
  my $finder       = $self->_resource_finder($context);
  my $subscription = MCP::Server::Subscription->new(id => $id, notifications => $filter);
  return $subscription->filter_resources(sub ($uri) {
    return undef unless my $resource = $finder->($uri);
    return $context->has_scope(@{$resource->scopes});
  });
}

sub _handle_prompts_get ($self, $params, $id, $context) {
  my $name = $params->{name}      // '';
  my $args = $params->{arguments} // {};
  _invalid_params("Prompt '$name' not found") unless my $prompt = $self->_find('prompts', 'name', $name, $context);
  $context->require_scope(@{$prompt->scopes});
  _invalid_params('Invalid arguments') unless ref $args eq 'HASH' && $prompt->validate_input($args);

  return $self->_with_state('prompts/get', $params, $context, sub { $prompt->call($args, $context) });
}

sub _handle_request ($self, $request, $id, $context) {
  $context->transport->prepare_request($request, $context);
  my ($result, $hints) = $self->_dispatch($request, $id, $context);

  my $respond = sub ($result) { $self->_response($result, $hints, $id, $context) };
  return $respond->($result) unless blessed $result;
  return $result             unless $result->isa('Mojo::Promise');
  return $result->then($respond)->catch(
    sub ($err = 'Unknown error') {
      $self->_error($err, $id, $context);
    }
  );
}

sub _handle_resources_read ($self, $params, $id, $context) {
  my $uri = $params->{uri} // '';
  _invalid_params("Resource '$uri' not found") unless my $resource = $self->_resource_finder($context)->($uri);
  $context->require_scope(@{$resource->scopes});

  my $result   = $self->_with_state('resources/read', $params, $context, sub { $resource->call($context) });
  my $is_retry = $context->input_responses || defined $context->request_state;
  return $result, $is_retry ? undef : $resource->cache_hints;
}

sub _handle_tools_call ($self, $params, $id, $context) {
  my $name = $params->{name}      // '';
  my $args = $params->{arguments} // {};
  _invalid_params("Tool '$name' not found") unless my $tool = $self->_find('tools', 'name', $name, $context);
  $context->require_scope(@{$tool->scopes});
  $context->transport->validate_tool_call($tool, $args, $context);
  _invalid_params('Invalid arguments') unless ref $args eq 'HASH';

  # Arguments that fail the input schema are tool execution errors, so the model can correct them
  return $tool->text_result("Invalid arguments for tool '$name'", {is_error => 1}) unless $tool->validate_input($args);

  return $self->_with_state('tools/call', $params, $context, sub { $self->_call_tool($tool, $args, $context) });
}

# The events can add primitives for some callers
sub _has ($self, $kind) { return @{$self->$kind} || $self->has_subscribers($kind) }

sub _invalid_params ($message, %attrs) { MCP::Exception->throw_error(INVALID_PARAMS, $message, %attrs) }

# Templates are resources too
sub _kinds ($self) {
  my @kinds = grep { $self->_has($_) } qw(prompts tools);
  push @kinds, 'resources' if grep { $self->_has($_) } qw(resources resource_templates);
  return \@kinds;
}

sub _list ($self, $kind, $field, $context) {
  my $all    = $self->primitives($kind, $context);
  my @listed = grep { $context->has_scope(@{$_->scopes}) } @$all;
  my $ttl    = min(map { $_->cache_ttl } @listed) // 0;

  my $is_private = $self->has_subscribers($kind) || grep { @{$_->scopes} } @$all;
  return {$field => [map { $_->entry } @listed]}, _cache_hints($ttl, $is_private ? 'private' : 'public');
}

sub _load_extension ($class) {
  my $e = load_class $class;
  die $e if ref $e;
  return !$e && $class->isa('MCP::Server::Extension');
}

sub _method_not_found ($method) {
  MCP::Exception->throw_error(METHOD_NOT_FOUND, "Method '$method' not found", status => 404);
}

sub _notify ($self, $method, $params = {}) {
  return scalar grep { $_->notify($method, $params) } @{$self->subscriptions};
}

sub _prepare_context ($params, $context) {
  my $meta = $params->{_meta} // {};

  my ($version, $capabilities, $info) = @$meta{(META_PROTOCOL_VERSION, META_CLIENT_CAPABILITIES, META_CLIENT_INFO)};
  _invalid_params('Missing protocol version', status => 400) unless defined $version;
  MCP::Exception->throw_error(
    UNSUPPORTED_PROTOCOL_VERSION, "Unsupported protocol version '$version'",
    data   => {supported => SUPPORTED_VERSIONS, requested => $version},
    status => 400
  ) unless grep { $_ eq $version } @{(SUPPORTED_VERSIONS)};
  _invalid_params('Missing client capabilities', status => 400) unless ref $capabilities eq 'HASH';
  _invalid_params('Invalid client info',         status => 400) unless ref($info // {}) eq 'HASH';

  $context->protocol_version($version)->client_capabilities($capabilities)->client_info($info);
  $context->log_level($meta->{+META_LOG_LEVEL})->progress_token($meta->{progressToken});
}

sub _resource_finder ($self, $context) {
  my %primitives;
  my $all = sub ($kind) { @{$primitives{$kind} //= $self->primitives($kind, $context)} };
  return sub ($uri) {
    my $resource = first { $_->uri eq $uri } $all->('resources');
    return $resource if $resource;
    for my $template ($all->('resource_templates')) {
      if ($resource = $template->match($uri)) { return $resource }
    }
    return undef;
  };
}

sub _response ($self, $result, $hints, $id, $context) {
  if (my $requests = $result->{inputRequests}) {
    my $missing = $context->missing_capabilities($requests);
    MCP::Exception->throw_error(
      MISSING_CLIENT_CAPABILITY, 'Missing required client capability',
      data   => {requiredCapabilities => $missing},
      status => 400
    ) if keys %$missing;
  }

  my $type = $result->{resultType} // 'complete';
  my %new  = (%$result, ($hints && $type eq 'complete' ? %$hints : ()), resultType => $type);
  $new{_meta} = {%{$result->{_meta} // {}}, META_SERVER_INFO() => $self->implementation};
  return {jsonrpc => '2.0', id => $id, result => \%new};
}

sub _validate_request ($request) {
  my $error = sub ($code, $message) { MCP::Exception->throw_error($code, $message, status => 400) };
  $error->(PARSE_ERROR, 'Invalid JSON-RPC request') unless ref $request eq 'HASH';

  my ($id, $method, $params) = @$request{qw(id method params)};
  $error->(INVALID_REQUEST, 'Invalid JSON-RPC id') if ref $id;
  $error->(INVALID_REQUEST, 'Missing JSON-RPC method') unless $method;
  $error->(INVALID_REQUEST, 'Invalid JSON-RPC method') if ref $method;
  $error->(INVALID_REQUEST, 'Invalid JSON-RPC parameters') if ref($params          // {}) ne 'HASH';
  $error->(INVALID_PARAMS,  'Invalid request metadata')    if ref($params->{_meta} // {}) ne 'HASH';
}

# State is only valid for the same caller repeating the same request, and never leaves the server unprotected
sub _with_state ($self, $method, $params, $context, $cb) {
  my $state = MCP::Server::RequestState->new(secret => $self->state_secret, timeout => $self->state_timeout);

  # The arguments might get changed later on
  my %request = %$params;
  my ($meta, $responses, $sealed) = delete @request{qw(_meta inputResponses requestState)};
  my $principal = $context->principal;
  my $binding   = encode_json([$method, defined $principal ? "$principal" : undef, \%request]);

  $context->input_responses($responses) if ref $responses eq 'HASH';
  if (defined $sealed) {
    my $data = $state->unseal($sealed, $binding) // _invalid_params('Invalid or expired request state');
    $context->request_state($data);
  }

  my $seal = sub ($result) {
    return $result unless defined(my $data = $result->{requestState});
    return {%$result, requestState => $state->seal($data, $binding)};
  };
  my $result = $cb->();
  return blessed $result ? $result->then($seal) : $seal->($result);
}

1;

=encoding utf8

=head1 NAME

MCP::Server - MCP server implementation

=head1 SYNOPSIS

  use MCP::Server;

  my $server = MCP::Server->new(name => 'MyServer');

  $server->tool(
    name         => 'echo',
    description  => 'Echo the input text',
    input_schema => {type => 'object', properties => {msg => {type => 'string'}}, required => ['msg']},
    code         => sub ($tool, $args) {
      return "Echo: $args->{msg}";
    }
  );

  $server->prompt(
    name        => 'echo',
    description => 'A prompt to demonstrate the echo tool',
    code        => sub ($prompt, $args) {
      return 'Use the echo tool with the message "Hello, World!"';
    }
  );

  $server->resource(
    uri         => 'file:///example.txt',
    name        => 'example',
    description => 'A simple text resource',
    mime_type   => 'text/plain',
    code        => sub ($resource) {
      return 'This is an example resource content.';
    }
  );

  $server->to_stdio;

=head1 DESCRIPTION

L<MCP::Server> is an MCP (Model Context Protocol) server.

=head1 EVENTS

L<MCP::Server> inherits all events from L<MCP::Implementation> and emits the following new ones.

=head2 prompts

  $server->on(prompts => sub ($server, $prompts, $context) { ... });

Emitted whenever the list of prompts is accessed.

=head2 resource_templates

  $server->on(resource_templates => sub ($server, $templates, $context) { ... });

Emitted whenever the list of resource templates is accessed.

=head2 resources

  $server->on(resources => sub ($server, $resources, $context) { ... });

Emitted whenever the list of resources is accessed.

=head2 tools

  $server->on(tools => sub ($server, $tools, $context) { ... });

Emitted whenever the list of tools is accessed.

=head1 ATTRIBUTES

L<MCP::Server> inherits all attributes from L<MCP::Implementation> and implements the following new ones.

=head2 cache_scope

  my $scope = $server->cache_scope;
  $server   = $server->cache_scope('private');

Cache scope advertised for C<server/discover> results, either C<public> or C<private>. Defaults to C<public>. Cache
hints for the other cacheable results are declared per primitive with L<MCP::Primitive/"cache_scope">.

=head2 cache_ttl

  my $ttl = $server->cache_ttl;
  $server = $server->cache_ttl(3_600_000);

How long C<server/discover> results may be cached, in milliseconds. Defaults to C<0>, which means the document must
be revalidated on every request.

=head2 extensions

  my $extensions = $server->extensions;
  $server        = $server->extensions({'com.example/my-extension' => {}});

Protocol extensions to advertise with C<server/discover>, as a hash reference with settings for every extension
identifier. Usually filled in by L</"extension">, defaults to an empty hash reference.

=head2 instructions

  my $instructions = $server->instructions;
  $server          = $server->instructions('Use the echo tool to repeat text.');

Free-form guidance for the model on how to use this server, returned by C<server/discover>. Omitted from the
document when C<undef>, which is the default.

=head2 log

  my $log = $server->log;
  $server = $server->log(Mojo::Log->new);

Where exceptions thrown by prompts, resources, and tools are reported, defaults to a L<Mojo::Log> object writing to
C<STDERR>, which is where an MCP host collects the output of a stdio server.

A server mounted in a L<Mojolicious> application with L</"to_action"> adopts the log of that application on its
first request, so exceptions end up wherever the rest of the application logs, with the same level and format. Set
this attribute yourself to opt out of that.

The caller never sees the exception itself, only that something went wrong, since it can easily contain file system
paths or connection strings.

=head2 name

  my $name = $server->name;
  $server  = $server->name('MyServer');

The name of the server, used for identification.

=head2 prompts

  my $prompts = $server->prompts;
  $server    = $server->prompts([MCP::Prompt->new]);

An array reference containing registered prompts.

=head2 resource_templates

  my $templates = $server->resource_templates;
  $server       = $server->resource_templates([MCP::ResourceTemplate->new]);

An array reference containing registered resource templates.

=head2 resources

  my $resources = $server->resources;
  $server      = $server->resources([MCP::Resource->new]);

An array reference containing registered resources.

=head2 state_secret

  my $secret = $server->state_secret;
  $server    = $server->state_secret($ENV{MY_MCP_SECRET});

Key used to authenticate the request state of C<input_required> results, which travels through the client and has to
be tamper proof. Defaults to 32 random bytes generated once per process.

That default is only correct for a single process. Under a pre-forking web server or behind a load balancer every
worker mints state the others reject, so retries fail instead of completing, and you have to configure the same secret
everywhere. Use at least 32 bytes from a cryptographically secure source, and keep it out of your code.

=head2 state_timeout

  my $seconds = $server->state_timeout;
  $server     = $server->state_timeout(60);

How long the request state of an C<input_required> result stays valid, in seconds. Defaults to C<300>, and should be
no longer than a client plausibly needs to gather the requested input.

=head2 subscriptions

  my $subscriptions = $server->subscriptions;
  $server           = $server->subscriptions([]);

Active L<MCP::Server::Subscription> objects of this process.

=head2 tools

  my $tools = $server->tools;
  $server   = $server->tools([MCP::Tool->new]);

An array reference containing registered tools.

=head1 METHODS

L<MCP::Server> inherits all methods from L<MCP::Implementation> and implements the following new ones.

=head2 add_method

  $server = $server->add_method('com.example/echo' => sub ($server, $params, $context) {...});

Add a protocol method, or throw an exception if there already is one with that name. The callback gets the parameters of
the request and an L<MCP::Server::Context> object, and returns the result as a hash reference, or a L<Mojo::Promise>
that resolves to one. Note that this method is B<EXPERIMENTAL> and might change without warning!

  $server->add_method('com.example/echo' => sub ($server, $params, $context) {
    $context->require_scope('mcp:echo');
    MCP::Exception->throw_error(INVALID_PARAMS, 'Missing message') unless defined $params->{msg};
    return {echo => $params->{msg}, cacheScope => 'public', ttlMs => 5000};
  });

Exceptions are answered with an C<InternalError>, unless they are L<MCP::Exception> objects. Asking for input with
L<MCP::Primitive/"input_required"> is not possible, the protocol only allows that for prompts, resources, and tools.

=head2 add_subscription

  $server = $server->add_subscription($subscription);

Start sending notifications to an L<MCP::Server::Subscription>, beginning with the acknowledgement. Used by transports.

=head2 extension

  my $skills = $server->extension('Skills');
  my $custom = $server->extension('MyApp::Extension', foo => 'bar');

Load an L<MCP::Server::Extension>, and add it to the server. The name is either short for a class in the
C<MCP::Server::Extension::> namespace, or a full class name, and all other arguments are passed to the constructor. Note
that this method is B<EXPERIMENTAL> and might change without warning!

=head2 handle

  my $response = $server->handle($request, $context);

Handle a JSON-RPC request and return a response, which may also be a L<Mojo::Promise>. A C<subscriptions/listen>
request yields an L<MCP::Server::Subscription> object instead, which the transport turns into a notification
stream. Notifications yield C<undef>.

=head2 notify_list_changed

  my $bool = $server->notify_list_changed('tools');

Send a C<notifications/$kind/list_changed> JSON-RPC notification to all clients that subscribed to it. Returns the number
of L</"subscriptions"> that have been notified.

=head2 notify_resource_updated

  my $bool = $server->notify_resource_updated('file:///path/to/resource.txt');

Send a C<notifications/resources/updated> JSON-RPC notification to all clients that subscribed to the resource with
this URI. Returns the number of L</"subscriptions"> that have been notified.

=head2 oauth_metadata

  my $metadata = $server->oauth_metadata(
    resource              => 'https://example.com/mcp',
    authorization_servers => ['https://auth.example.com']
  );

Build an OAuth 2.0 Protected Resource Metadata document from the given fields, to be served from
C</.well-known/oauth-protected-resource>. Unless C<scopes_supported> is provided, it is filled in with the sorted
union of all scopes declared by registered tools, prompts, resources, and resource templates.

=head2 primitives

  my $tools = $server->primitives('tools', $context);

Everything of one kind that exists for the caller of the current request, which is what has been registered with the
server after it was changed by the matching event in L</"EVENTS">. The kinds are C<prompts>, C<resource_templates>,
C<resources>, and C<tools>. Scopes are not checked. Note that this method is B<EXPERIMENTAL> and might change without
warning!

=head2 prompt

  my $prompt = $server->prompt(
    name        => 'my_prompt',
    description => 'A sample prompt',
    arguments   => [{name => 'foo', description => 'Whatever', required => 1}],
    code        => sub ($prompt, $args) { ... }
  );

Register a new prompt with the server.

=head2 remove_subscription

  $server = $server->remove_subscription($subscription);

Stop sending notifications to an L<MCP::Server::Subscription>. Used by transports.

=head2 resource

  my $resource = $server->resource(
    uri         => 'file://my_resource',
    name        => 'sample_resource',
    description => 'A sample resource',
    mime_type   => 'text/plain',
    code        => sub ($resource) { ... }
  );

Register a new resource with the server.

=head2 resource_template

  my $template = $server->resource_template(
    uri_template => 'user://{name}/profile',
    name         => 'profile',
    description  => 'A sample resource template',
    code         => sub ($resource, $args) { ... }
  );

Register a new resource template with the server, see L<MCP::ResourceTemplate/"uri_template"> for the supported
syntax. Resources registered with L</"resource"> take precedence.

=head2 to_action

  my $action = $server->to_action;
  my $action = $server->to_action({streaming => 1});

Convert the server to a L<Mojolicious> action. Any options are passed through to the constructor of
L<MCP::Server::Transport::HTTP>; in particular, C<< streaming => 1 >> opts in to C<subscriptions/listen>, the
long-lived notification stream.

=head2 to_stdio

  $server->to_stdio;

Handles JSON-RPC requests over standard input/output.

=head2 tool

  my $tool = $server->tool(
    name         => 'my_tool',
    description  => 'A sample tool',
    input_schema => {type => 'object', properties => {foo => {type => 'string'}}},
    code         => sub ($tool, $args) { ... }
  );

Register a new tool with the server.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
