/*
 * Smoothing of the view when the server puts the player's prediction right.
 *
 * The engine predicts the player from where the server last had them. When
 * the server's word disagrees with what was predicted, as after someone
 * else's splash, a platform, or a lost packet, the engine's player jumps to
 * the corrected place on the next frame. The higher the ping, the further the
 * prediction has run ahead before the word comes, and the bigger the jump.
 *
 * The movement keeps the corrected place. Only the view is held back where it
 * was, by how far the player was put right, and let go of that over a few
 * frames, halving every cl_predict_smoothview * 80 ms. This is unezQuake's
 * cl_predict_smoothview, with its limits.
 *
 * How far the player was put right is found the way unezQuake finds it: the
 * player's movement is replayed with the engine's own physics from each new
 * state the server sends, and where that puts them after the command the last
 * replay ended on is set against where the last replay had them. pmove_org
 * cannot stand in for that: it is drawn part way between two commands, and
 * says nothing of where a past command was predicted to end.
 */

const float SMOOTH_MIN_ERROR	= 1;	// less than this is noise, not a miss
const float SMOOTH_SNAP_ERROR	= 160;	// this or more is a teleport or the like: no smoothing
const float SMOOTH_MAX_OFFSET	= 96;	// the view is never held back further than this
const float SMOOTH_HALF_LIFE	= 0.08;	// at cl_predict_smoothview 1
const float SMOOTH_MAX_DT		= 0.1;	// a longer frame decays as much as this

// 0 lets the view jump to where the server puts the player
var float autocvar_cl_predict_smoothview = 0;

static entity	smooth_sim;
static vector	smooth_nudge;		// how far the view is held back from the player
static float	smooth_last_time;
static vector	smooth_last_view;
static vector	smooth_last_origin;
static float	smooth_have_origin;

/*
 * ezQuake draws the player between where the last two commands left them, and
 * a correction moves only where the newest one does, so the engine shows it
 * bit by bit until the next command starts. The newest error is held back from
 * the view in step with that: none of it while the engine shows none.
 */
static vector	smooth_pend;		// the newest error, until the engine shows all of it
static float	smooth_pend_cmd;	// the command it was found on
static float	smooth_pend_frac;	// and how far the view had got through it
static float	smooth_pend_shown;
static float	smooth_left_mover;
static float	smooth_clip_ramp;

// the newest state from the server, waiting for the next view to be replayed from
static float	smooth_base_pending;
static float	smooth_base_frame;
static vector	smooth_base_org;
static vector	smooth_base_vel;
static float	smooth_base_onground;
static float	smooth_base_jumpheld;
static float	smooth_base_onmover;

// where the last replay left the player, and after which command
static float	smooth_check_frame;
static vector	smooth_check_org;

void Smooth_Reset(void)
{
	smooth_nudge = '0 0 0';
	smooth_pend = '0 0 0';
	smooth_check_frame = 0;
	smooth_have_origin = FALSE;
	smooth_left_mover = FALSE;
	smooth_clip_ramp = FALSE;
}

void Smooth_ServerState(float frame, vector org, vector vel, float flags)
{
	if (frame <= smooth_base_frame)
		return;		// the same state can arrive again

	smooth_base_frame = frame;
	smooth_base_org = org;
	smooth_base_vel = vel;
	smooth_base_onground = flags & MOVEINFO_ONGROUND;
	smooth_base_jumpheld = flags & MOVEINFO_JUMPHELD;
	smooth_base_onmover = flags & MOVEINFO_ONMOVER;
	smooth_base_pending = TRUE;
}

/*
 * Whether the player stands on something that moves. A platform carries them
 * on the server where the engine's prediction may not, and that is for entity
 * prediction to put right, not for the view to hide.
 */
static float Smooth_OnMover(vector org)
{
	tracebox(org, '-16 -16 -24', '16 16 32', org - '0 0 2', MOVE_NOMONSTERS, world);
	return trace_fraction < 1 && trace_ent != world;
}

static void Smooth_AddError(vector diff)
{
	float len = vlen(diff);

	/*
	 * A hook's pull or the kick of the player's own splash is replayed in
	 * move.qc and already shifts the view; the engine's physics alone misses
	 * it, and that is no miss of the view's.
	 */
	if (move_view_shift != '0 0 0')
		return;

	if (len >= SMOOTH_SNAP_ERROR)
	{
		smooth_nudge = '0 0 0';
		smooth_pend = '0 0 0';
		return;
	}

	if (len <= SMOOTH_MIN_ERROR)
		return;

	if (autocvar_cl_predict_debug)
		print(sprintf("smooth: put right by %g units\n", len));

	smooth_nudge = smooth_nudge + diff;
	smooth_pend = diff;
	smooth_pend_cmd = clientcommandframe;
	smooth_pend_frac = Move_ViewFraction();
	smooth_pend_shown = -1;
	smooth_clip_ramp = smooth_left_mover;

	len = vlen(smooth_nudge);
	if (len > SMOOTH_MAX_OFFSET)
		smooth_nudge = smooth_nudge * (SMOOTH_MAX_OFFSET / len);
}

/*
 * The commands the server has not run yet, replayed from its newest state up
 * to the last one sent. The command still being put together is left out: it
 * changes until it is sent.
 */
static void Smooth_Replay(void)
{
	float f;
	float found = FALSE;
	float last = 0;

	smooth_base_pending = FALSE;

	if (smooth_base_onmover)
	{
		// The support motion belongs to the mover. Discard this baseline
		// so it cannot be compared to the first replay after leaving it.
		smooth_check_frame = 0;
		smooth_left_mover = TRUE;
		return;
	}

	if (!smooth_sim)
		smooth_sim = spawn();

	setsize(smooth_sim, '-16 -16 -24', '16 16 32');
	setorigin(smooth_sim, smooth_base_org);
	smooth_sim.velocity = smooth_base_vel;
	smooth_sim.flags = smooth_base_onground ? FL_ONGROUND : 0;
	smooth_sim.pmove_flags = smooth_base_jumpheld ? PMF_JUMP_HELD : 0;
	smooth_sim.movetype = MOVETYPE_WALK;
	smooth_sim.solid = SOLID_NOT;
	smooth_sim.entnum = player_localentnum;

	if (smooth_check_frame == smooth_base_frame)
	{
		Smooth_AddError(smooth_check_org - smooth_base_org);
		found = TRUE;
	}

	for (f = smooth_base_frame + 1; f < clientcommandframe; f++)
	{
		if (!getinputstate(f))
			break;

		runstandardplayerphysics(smooth_sim);
		last = f;

		if (!found && f == smooth_check_frame)
		{
			if (!Smooth_OnMover(smooth_sim.origin))
				Smooth_AddError(smooth_check_org - smooth_sim.origin);
			found = TRUE;
		}
	}

	if (last)
	{
		smooth_check_frame = last;
		smooth_check_org = smooth_sim.origin;
	}
	else
	{
		smooth_check_frame = smooth_base_frame;
		smooth_check_org = smooth_base_org;
	}
}

static vector Smooth_Offset(vector player_org)
{
	float dt = bound(0, cltime - smooth_last_time, SMOOTH_MAX_DT);
	float half_life;

	smooth_last_time = cltime;

	if (autocvar_cl_predict_smoothview < 0.1 || !player_playable)
	{
		Smooth_Reset();
		smooth_base_pending = FALSE;
		return '0 0 0';
	}

	if (smooth_base_pending)
	{
		Smooth_Replay();
		if (smooth_base_onground && !smooth_base_onmover)
			smooth_left_mover = FALSE;
		/*
		 * The engine may already have drawn part of a newly received
		 * correction. Account for that part on this frame, then follow
		 * the rest of its interpolation.
		 */
		if (smooth_pend != '0 0 0' && smooth_pend_shown < 0)
		{
			vector delta = smooth_last_origin - player_org;
			smooth_pend_shown = smooth_have_origin
				? bound(0, (delta * smooth_pend) / (smooth_pend * smooth_pend), 1)
				: 0;
			if (smooth_clip_ramp)
			{
				// During the fall from a mover, later interpolation
				// fractions must not restore a wall-blocked offset.
				tracebox(player_org, '-16 -16 -24', '16 16 32',
				          player_org + smooth_nudge, MOVE_NOMONSTERS, world);
				if (trace_fraction < 1)
				{
					smooth_nudge = trace_endpos - player_org;
					smooth_pend = smooth_pend * trace_fraction;
				}
			}
		}
	}

	if (vlen(smooth_nudge) <= SMOOTH_MIN_ERROR)
	{
		smooth_nudge = '0 0 0';
		return '0 0 0';
	}

	half_life = bound(0.025, SMOOTH_HALF_LIFE * autocvar_cl_predict_smoothview, 0.25);
	smooth_nudge = smooth_nudge * pow(0.5, dt / half_life);

	if (vlen(smooth_nudge) <= SMOOTH_MIN_ERROR)
	{
		smooth_nudge = '0 0 0';
		return '0 0 0';
	}

	vector ofs = smooth_nudge;

	if (smooth_pend != '0 0 0')
	{
		float shown = 1;

		if (clientcommandframe == smooth_pend_cmd && smooth_pend_frac < 1)
		{
			float fraction = bound(0, (Move_ViewFraction() - smooth_pend_frac) / (1 - smooth_pend_frac), 1);
			shown = smooth_pend_shown + (1 - smooth_pend_shown) * fraction;
		}

		if (shown >= 1)
			smooth_pend = '0 0 0';
		else
			ofs = ofs - smooth_pend * (1 - shown);
	}

	// the view never goes into a wall for it
	tracebox(player_org, '-16 -16 -24', '16 16 32', player_org + ofs, MOVE_NOMONSTERS, world);
	vector clipped = trace_endpos - player_org;
	if (smooth_clip_ramp && trace_fraction < 1)
	{
		// Finish this ramp at the clipped position. A blocked remainder
		// must not jump back when the path clears.
		smooth_nudge = clipped;
		smooth_pend = '0 0 0';
	}
	return clipped;
}

/*
 * Every view frame, how far the view is to be moved. With cl_predict_debug 2,
 * how far it moved since the last frame and how far it is held back, to see a
 * correction as one jump or as a glide.
 */
vector Smooth_ViewOffset(vector player_org)
{
	vector ofs = Smooth_Offset(player_org);

	if (autocvar_cl_predict_debug > 1)
		print(sprintf("smoothview: t=%g moved %g nudge %g\n", cltime,
		              vlen(player_org + ofs - smooth_last_view), vlen(ofs)));

	smooth_last_view = player_org + ofs;
	smooth_last_origin = player_org;
	smooth_have_origin = player_playable && autocvar_cl_predict_smoothview >= 0.1;
	return ofs;
}
