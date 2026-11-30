-- El número de serie del radiador pertenece al vehículo: se captura al darlo
-- de alta, llega solo a cada orden y, si cambia en una orden, se actualiza en
-- el vehículo. Cada orden conserva la serie que tenía.

ALTER TABLE public.vehicle
    ADD COLUMN radiator_serial_number VARCHAR(50),
    ADD CONSTRAINT vehicle_radiator_serial_not_blank
        CHECK (radiator_serial_number IS NULL OR btrim(radiator_serial_number) <> '');

-- Vehículos existentes: la serie de su orden más reciente que la tenga.
UPDATE public.vehicle AS vehicle
SET radiator_serial_number = latest.serial
FROM (
    SELECT DISTINCT ON (service.vehicle_id)
        service.vehicle_id,
        btrim(service.radiator_serial_number) AS serial
    FROM public.service AS service
    WHERE service.vehicle_id IS NOT NULL
      AND nullif(btrim(service.radiator_serial_number), '') IS NOT NULL
      AND service.status <> 'CANCELLED'
    ORDER BY service.vehicle_id, service.created_at DESC, service.id DESC
) AS latest
WHERE vehicle.id = latest.vehicle_id;

-- La serie capturada en la orden más reciente del vehículo pasa al vehículo.
CREATE FUNCTION public.sync_vehicle_radiator_serial_v1()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    IF NEW.vehicle_id IS NULL
       OR nullif(btrim(NEW.radiator_serial_number), '') IS NULL
       OR NEW.status = 'CANCELLED' THEN
        RETURN NEW;
    END IF;
    -- Editing an older order must not overwrite what a newer one captured.
    IF EXISTS (
        SELECT 1
        FROM public.service AS newer
        WHERE newer.vehicle_id = NEW.vehicle_id
          AND newer.id <> NEW.id
          AND newer.status <> 'CANCELLED'
          AND nullif(btrim(newer.radiator_serial_number), '') IS NOT NULL
          AND (newer.created_at, newer.id) > (NEW.created_at, NEW.id)
    ) THEN
        RETURN NEW;
    END IF;
    UPDATE public.vehicle
    SET radiator_serial_number = btrim(NEW.radiator_serial_number),
        updated_at = now()
    WHERE id = NEW.vehicle_id
      AND radiator_serial_number IS DISTINCT FROM btrim(NEW.radiator_serial_number);
    RETURN NEW;
END;
$$;

CREATE TRIGGER service_sync_vehicle_radiator_serial
    AFTER INSERT OR UPDATE OF radiator_serial_number, vehicle_id ON public.service
    FOR EACH ROW
    EXECUTE FUNCTION public.sync_vehicle_radiator_serial_v1();

REVOKE ALL ON FUNCTION public.sync_vehicle_radiator_serial_v1() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.save_client_with_vehicles_v1(p_payload jsonb, p_actor_user_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    client_row public.client%ROWTYPE;
    vehicle_row public.vehicle%ROWTYPE;
    vehicle_payload JSONB;
    client_external_id UUID;
    vehicle_external_id UUID;
    normalized_phone TEXT;
    car_model_id_value INTEGER;
    model_year_value SMALLINT;
    client_was_reconciled BOOLEAN := false;
    client_was_idempotent_replay BOOLEAN := false;
BEGIN
    PERFORM public.assert_staff_actor_v1(p_actor_user_id);

    IF p_payload IS NULL OR jsonb_typeof(p_payload) <> 'object' THEN
        RAISE EXCEPTION 'CLIENT_PAYLOAD_INVALID' USING ERRCODE = '22023';
    END IF;

    IF p_payload ? 'client_id' THEN
        SELECT *
        INTO client_row
        FROM public.client
        WHERE id = (p_payload->>'client_id')::INTEGER
          AND active = true
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'CLIENT_NOT_FOUND' USING ERRCODE = 'P0002';
        END IF;
    ELSE
        BEGIN
            client_external_id := (p_payload->>'external_id')::UUID;
        EXCEPTION WHEN OTHERS THEN
            RAISE EXCEPTION 'CLIENT_EXTERNAL_ID_INVALID' USING ERRCODE = '22023';
        END;

        IF nullif(btrim(p_payload->>'client_name'), '') IS NULL THEN
            RAISE EXCEPTION 'CLIENT_NAME_REQUIRED' USING ERRCODE = '23502';
        END IF;

        normalized_phone := public.normalize_phone_v1(p_payload->>'phone_number');
        IF normalized_phone IS NULL THEN
            RAISE EXCEPTION 'CLIENT_PHONE_INVALID' USING ERRCODE = '22023';
        END IF;

        PERFORM pg_advisory_xact_lock(hashtextextended(normalized_phone, 0));

        SELECT *
        INTO client_row
        FROM public.client
        WHERE external_id = client_external_id
        FOR UPDATE;

        client_was_idempotent_replay := FOUND;

        IF FOUND AND client_row.phone_normalized <> normalized_phone THEN
            RAISE EXCEPTION 'CLIENT_EXTERNAL_ID_CONFLICT'
                USING ERRCODE = '23505';
        END IF;

        IF NOT FOUND THEN
            SELECT *
            INTO client_row
            FROM public.client
            WHERE phone_normalized = normalized_phone
              AND active = true
            FOR UPDATE;

            client_was_reconciled := FOUND;
        END IF;

        IF NOT FOUND THEN
            INSERT INTO public.client (
                external_id,
                client_name,
                phone_number,
                comments
            )
            VALUES (
                client_external_id,
                btrim(p_payload->>'client_name'),
                btrim(p_payload->>'phone_number'),
                nullif(btrim(p_payload->>'comments'), '')
            )
            RETURNING * INTO client_row;
        END IF;
    END IF;

    IF p_payload ? 'secondary_phone_number' THEN
        IF jsonb_typeof(p_payload->'secondary_phone_number') NOT IN ('string', 'null') THEN
            RAISE EXCEPTION 'CLIENT_SECONDARY_PHONE_INVALID' USING ERRCODE = '22023';
        END IF;
        IF nullif(btrim(p_payload->>'secondary_phone_number'), '') IS NOT NULL
           AND public.normalize_phone_v1(p_payload->>'secondary_phone_number') IS NULL THEN
            RAISE EXCEPTION 'CLIENT_SECONDARY_PHONE_INVALID' USING ERRCODE = '22023';
        END IF;
        IF public.normalize_phone_v1(p_payload->>'secondary_phone_number') = client_row.phone_normalized THEN
            RAISE EXCEPTION 'CLIENT_SECONDARY_PHONE_DUPLICATE' USING ERRCODE = '22023';
        END IF;
        -- A retry or phone reconciliation must never overwrite an existing contact.
        IF NOT (p_payload ? 'client_id') AND (client_was_reconciled OR client_was_idempotent_replay) THEN
            IF nullif(btrim(p_payload->>'secondary_phone_number'), '') IS NOT NULL
               AND public.normalize_phone_v1(p_payload->>'secondary_phone_number')
               IS DISTINCT FROM public.normalize_phone_v1(client_row.secondary_phone_number) THEN
                RAISE EXCEPTION 'CLIENT_SECONDARY_PHONE_CONFLICT' USING ERRCODE = '23505';
            END IF;
        ELSE
            UPDATE public.client SET secondary_phone_number = nullif(btrim(p_payload->>'secondary_phone_number'), ''),
                updated_at = now() WHERE id = client_row.id;
        END IF;
    END IF;

    -- Editing an existing client may update its name and comments.
    IF p_payload ? 'client_id' THEN
        IF p_payload ? 'client_name' THEN
            IF nullif(btrim(p_payload->>'client_name'), '') IS NULL THEN
                RAISE EXCEPTION 'CLIENT_NAME_REQUIRED' USING ERRCODE = '23502';
            END IF;
            UPDATE public.client SET client_name = btrim(p_payload->>'client_name'), updated_at = now()
            WHERE id = client_row.id;
        END IF;
        IF p_payload ? 'comments' THEN
            UPDATE public.client SET comments = nullif(btrim(p_payload->>'comments'), ''), updated_at = now()
            WHERE id = client_row.id;
        END IF;
    END IF;

    IF p_payload ? 'vehicles'
       AND jsonb_typeof(p_payload->'vehicles') <> 'array' THEN
        RAISE EXCEPTION 'CLIENT_VEHICLES_MUST_BE_ARRAY' USING ERRCODE = '22023';
    END IF;

    FOR vehicle_payload IN
        SELECT value
        FROM jsonb_array_elements(coalesce(p_payload->'vehicles', '[]'::JSONB))
    LOOP
        IF jsonb_typeof(vehicle_payload) <> 'object' THEN
            RAISE EXCEPTION 'VEHICLE_PAYLOAD_INVALID' USING ERRCODE = '22023';
        END IF;

        BEGIN
            vehicle_external_id := (vehicle_payload->>'external_id')::UUID;
        EXCEPTION WHEN OTHERS THEN
            RAISE EXCEPTION 'VEHICLE_EXTERNAL_ID_INVALID' USING ERRCODE = '22023';
        END;

        car_model_id_value := NULL;
        model_year_value := NULL;
        IF vehicle_payload ? 'car_model_id'
           AND vehicle_payload->>'car_model_id' IS NOT NULL THEN
            car_model_id_value := (vehicle_payload->>'car_model_id')::INTEGER;

            IF NOT EXISTS (
                SELECT 1
                FROM public.car_model
                WHERE id = car_model_id_value
                  AND active = true
            ) THEN
                RAISE EXCEPTION 'VEHICLE_CAR_MODEL_NOT_FOUND'
                    USING ERRCODE = '23503';
            END IF;
        END IF;

        IF vehicle_payload ? 'model_year'
           AND vehicle_payload->>'model_year' IS NOT NULL THEN
            model_year_value := (vehicle_payload->>'model_year')::SMALLINT;
        END IF;

        SELECT *
        INTO vehicle_row
        FROM public.vehicle
        WHERE external_id = vehicle_external_id
        FOR UPDATE;

        IF FOUND THEN
            IF vehicle_row.car_model_id IS DISTINCT FROM car_model_id_value
               OR vehicle_row.model_year IS DISTINCT FROM model_year_value
               OR vehicle_row.plate_normalized IS DISTINCT FROM
                    public.normalize_vehicle_plate_v1(vehicle_payload->>'plate') THEN
                RAISE EXCEPTION 'VEHICLE_EXTERNAL_ID_CONFLICT'
                    USING ERRCODE = '23505';
            END IF;
        ELSE
            -- A client cannot hold two active vehicles with the same plate; the shop's
            -- placeholders for vehicles without plates or parts brought by hand may repeat.
            IF public.normalize_vehicle_plate_v1(vehicle_payload->>'plate') IS NOT NULL
               AND public.normalize_vehicle_plate_v1(vehicle_payload->>'plate') NOT IN ('SINPLACAS', 'ALAMANO')
               AND EXISTS (
                   SELECT 1
                   FROM public.client_vehicle AS existing_link
                   JOIN public.vehicle AS existing_vehicle ON existing_vehicle.id = existing_link.vehicle_id
                   WHERE existing_link.client_id = client_row.id
                     AND existing_link.active = true
                     AND existing_vehicle.active = true
                     AND existing_vehicle.plate_normalized = public.normalize_vehicle_plate_v1(vehicle_payload->>'plate')
               ) THEN
                RAISE EXCEPTION 'VEHICLE_PLATE_DUPLICATE' USING ERRCODE = '23505';
            END IF;
            INSERT INTO public.vehicle (
                external_id,
                car_model_id,
                model_year,
                version,
                color,
                plate,
                radiator_serial_number
            )
            VALUES (
                vehicle_external_id,
                car_model_id_value,
                model_year_value,
                nullif(btrim(vehicle_payload->>'version'), ''),
                nullif(btrim(vehicle_payload->>'color'), ''),
                nullif(btrim(vehicle_payload->>'plate'), ''),
                upper(nullif(btrim(vehicle_payload->>'radiator_serial_number'), ''))
            )
            RETURNING * INTO vehicle_row;
        END IF;

        INSERT INTO public.client_vehicle (
            client_id,
            vehicle_id,
            comments,
            active
        )
        VALUES (
            client_row.id,
            vehicle_row.id,
            nullif(btrim(vehicle_payload->>'comments'), ''),
            true
        )
        ON CONFLICT (client_id, vehicle_id)
        DO UPDATE SET
            comments = coalesce(EXCLUDED.comments, public.client_vehicle.comments),
            active = true,
            updated_at = now();
    END LOOP;

    RETURN public.client_public_json_v1(client_row.id)
        || jsonb_build_object(
            'reconciled_by_phone', client_was_reconciled,
            'idempotent_replay', client_was_idempotent_replay
        );
END;
$function$;

CREATE OR REPLACE FUNCTION public.client_public_json_v1(p_client_id integer)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
    SELECT jsonb_build_object(
        'id', client.id,
        'external_id', client.external_id,
        'client_name', client.client_name,
        'phone_number', client.phone_number,
        'secondary_phone_number', client.secondary_phone_number,
        'phone_normalized', client.phone_normalized,
        'comments', client.comments,
        'active', client.active,
        'created_at', client.created_at,
        'updated_at', client.updated_at,
        'vehicles', coalesce((
            SELECT jsonb_agg(
                jsonb_build_object(
                    'client_vehicle_id', client_vehicle.id,
                    'id', vehicle.id,
                    'external_id', vehicle.external_id,
                    'car_model_id', vehicle.car_model_id,
                    'model_year', vehicle.model_year,
                    'version', vehicle.version,
                    'color', vehicle.color,
                    'plate', vehicle.plate,
                    'plate_normalized', vehicle.plate_normalized,
                    'radiator_serial_number', vehicle.radiator_serial_number,
                    'comments', client_vehicle.comments,
                    'active', vehicle.active,
                    'car_model', CASE WHEN car_model.id IS NULL THEN NULL ELSE
                        jsonb_build_object(
                            'id', car_model.id,
                            'name', car_model.name,
                            'brand', CASE WHEN brand.id IS NULL THEN NULL ELSE
                                jsonb_build_object('id', brand.id, 'name', brand.name)
                            END
                        )
                    END
                )
                ORDER BY vehicle.created_at, vehicle.id
            )
            FROM public.client_vehicle AS client_vehicle
            JOIN public.vehicle AS vehicle
              ON vehicle.id = client_vehicle.vehicle_id
             AND vehicle.active = true
            LEFT JOIN public.car_model AS car_model
              ON car_model.id = vehicle.car_model_id
            LEFT JOIN public.brand AS brand
              ON brand.id = car_model.brand_id
            WHERE client_vehicle.client_id = client.id
              AND client_vehicle.active = true
        ), '[]'::JSONB)
    )
    FROM public.client AS client
    WHERE client.id = p_client_id
      AND client.active = true
$function$;

CREATE OR REPLACE FUNCTION public.search_services_v1(p_folio text DEFAULT NULL::text, p_date_from date DEFAULT NULL::date, p_date_to date DEFAULT NULL::date, p_phone text DEFAULT NULL::text, p_plate text DEFAULT NULL::text, p_status text DEFAULT NULL::text, p_client_id integer DEFAULT NULL::integer, p_limit integer DEFAULT 50, p_offset integer DEFAULT 0, p_query text DEFAULT NULL::text, p_category text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    result JSONB;
    normalized_phone TEXT := public.normalize_phone_v1(p_phone);
    normalized_plate TEXT := public.normalize_vehicle_plate_v1(p_plate);
    safe_limit INTEGER := greatest(1, least(coalesce(p_limit, 50), 100));
    safe_offset INTEGER := greatest(coalesce(p_offset, 0), 0);
BEGIN
    WITH matching_services AS (
        SELECT service.id
        FROM public.service AS service
        JOIN public.client AS client ON client.id = service.client_id
        LEFT JOIN public.vehicle AS vehicle ON vehicle.id = service.vehicle_id
        LEFT JOIN public.car_model AS car_model ON car_model.id = vehicle.car_model_id
        LEFT JOIN public.brand AS brand ON brand.id = car_model.brand_id
        LEFT JOIN public.service_tower_assignment AS tower_assignment ON tower_assignment.service_id = service.id
        LEFT JOIN public.workshop_tower AS tower ON tower.id = tower_assignment.tower_id
        WHERE (
                nullif(btrim(p_folio), '') IS NULL
                OR concat_ws('-', service.folio_series, service.folio_number::TEXT)
                    ILIKE '%' || btrim(p_folio) || '%'
                OR service.provisional_reference ILIKE '%' || btrim(p_folio) || '%'
              )
          AND (p_date_from IS NULL OR service.service_date >= p_date_from)
          AND (p_date_to IS NULL OR service.service_date <= p_date_to)
          AND (
                nullif(btrim(p_phone), '') IS NULL
                OR (normalized_phone IS NOT NULL AND client.phone_normalized = normalized_phone)
              )
          AND (
                nullif(btrim(p_plate), '') IS NULL
                OR (normalized_plate IS NOT NULL AND vehicle.plate_normalized = normalized_plate)
              )
          -- Deleted orders only show up when asked for explicitly.
          AND (
                (p_status IS NULL AND service.status <> 'CANCELLED')
                OR service.status = upper(p_status)
              )
          AND (p_category IS NULL OR service.category = upper(p_category))
          AND (p_client_id IS NULL OR service.client_id = p_client_id)
          -- Free text: every word must appear in the order, its client or its vehicle.
          AND (
                nullif(btrim(p_query), '') IS NULL
                OR NOT EXISTS (
                    SELECT 1
                    FROM regexp_split_to_table(btrim(p_query), '\s+') AS term
                    WHERE concat_ws(
                          ' ',
                          service.folio_number::TEXT,
                          service.provisional_reference,
                          client.client_name,
                          client.phone_number,
                          client.phone_normalized,
                          client.secondary_phone_number,
                          brand.name,
                          car_model.name,
                          vehicle.model_year::TEXT,
                          vehicle.color,
                          vehicle.plate,
                          vehicle.plate_normalized,
                          service.part_description,
                          service.radiator_serial_number,
                          vehicle.radiator_serial_number,
                          service.reported_failure_summary,
                          tower.name
                       ) NOT ILIKE '%' || term || '%'
                )
              )
    ),
    page AS (
        SELECT service.id
        FROM matching_services
        JOIN public.service ON service.id = matching_services.id
        ORDER BY service.created_at DESC, service.id DESC
        LIMIT safe_limit OFFSET safe_offset
    )
    SELECT jsonb_build_object(
        'data', coalesce((
            SELECT jsonb_agg(public.service_public_json_v1(page.id))
            FROM page
        ), '[]'::JSONB),
        'pagination', jsonb_build_object(
            'limit', safe_limit,
            'offset', safe_offset,
            'total', (SELECT count(*) FROM matching_services)
        )
    )
    INTO result;

    RETURN result;
END;
$function$;
