-- =====================================================================
-- File 11 : FIX -- one vehicle cannot hold two overlapping reservations
-- Bug: sp_allocate_slot had no vehicle-overlap check and no trigger enforced it,
--      so auto-allocating twice gave one vehicle several slots at the same time.
-- Run on EVERY database (local AND Railway), after files 01-04.
-- Replaces: trg_reservation_bi, trg_reservation_bu, sp_reserve_slot, sp_allocate_slot
-- =====================================================================
USE smart_parking;

DROP TRIGGER   IF EXISTS trg_reservation_bi;
DROP TRIGGER   IF EXISTS trg_reservation_bu;
DROP PROCEDURE IF EXISTS sp_reserve_slot;
DROP PROCEDURE IF EXISTS sp_allocate_slot;

DELIMITER $$

CREATE TRIGGER trg_reservation_bi BEFORE INSERT ON reservation
FOR EACH ROW
BEGIN
  DECLARE v_cnt INT DEFAULT 0;
  IF NEW.status = 'CONFIRMED' THEN
    IF fn_is_slot_free(NEW.slot_id, NEW.start_time, NEW.end_time, NULL) = 0 THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Trigger: overlapping booking for this slot';
    END IF;
    SELECT COUNT(*) INTO v_cnt FROM reservation
     WHERE vehicle_id = NEW.vehicle_id AND status = 'CONFIRMED'
       AND start_time < NEW.end_time AND end_time > NEW.start_time;
    IF v_cnt > 0 THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Trigger: vehicle already has an overlapping reservation';
    END IF;
  END IF;
END$$

CREATE TRIGGER trg_reservation_bu BEFORE UPDATE ON reservation
FOR EACH ROW
BEGIN
  DECLARE v_cnt INT DEFAULT 0;
  IF NEW.status = 'CONFIRMED'
     AND (NEW.slot_id <> OLD.slot_id OR NEW.vehicle_id <> OLD.vehicle_id OR NEW.start_time <> OLD.start_time
          OR NEW.end_time <> OLD.end_time OR OLD.status <> 'CONFIRMED') THEN
    IF fn_is_slot_free(NEW.slot_id, NEW.start_time, NEW.end_time, OLD.res_id) = 0 THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Trigger: reschedule would overlap another booking';
    END IF;
    SELECT COUNT(*) INTO v_cnt FROM reservation
     WHERE vehicle_id = NEW.vehicle_id AND status = 'CONFIRMED' AND res_id <> OLD.res_id
       AND start_time < NEW.end_time AND end_time > NEW.start_time;
    IF v_cnt > 0 THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Trigger: vehicle already has an overlapping reservation';
    END IF;
  END IF;
END$$

-- Lock order everywhere: VEHICLE row first, then SLOT row (prevents deadlocks between the two procedures)
CREATE PROCEDURE sp_reserve_slot(
  IN  p_user_id INT, IN p_vehicle_id INT, IN p_slot_id INT,
  IN  p_start DATETIME, IN p_end DATETIME, IN p_demo_delay INT,
  OUT p_res_id INT, OUT p_msg VARCHAR(200))
BEGIN
  DECLARE v_slot_status VARCHAR(20);
  DECLARE v_slot_vtype  INT;
  DECLARE v_owner       INT;
  DECLARE v_veh_vtype   INT;
  DECLARE v_user_status VARCHAR(20);
  DECLARE v_cnt         INT DEFAULT 0;
  DECLARE v_err         VARCHAR(200);

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_err = MESSAGE_TEXT;
    ROLLBACK;
    SET p_res_id = NULL;
    SET p_msg = CONCAT('FAILED: ', v_err);
  END;

  SET p_res_id = NULL;
  SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
  START TRANSACTION;

  SELECT owner_id, vtype_id INTO v_owner, v_veh_vtype
    FROM vehicle WHERE vehicle_id = p_vehicle_id FOR UPDATE;
  IF v_owner IS NULL OR v_owner <> p_user_id THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Vehicle does not belong to this user';
  END IF;

  SELECT status, vtype_id INTO v_slot_status, v_slot_vtype
    FROM parking_slot WHERE slot_id = p_slot_id FOR UPDATE;
  IF v_slot_status IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Slot does not exist';
  END IF;
  IF v_slot_status <> 'ACTIVE' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Slot is under maintenance';
  END IF;
  IF p_demo_delay > 0 THEN DO SLEEP(p_demo_delay); END IF;

  IF p_start < NOW() OR p_end <= p_start THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Invalid time window (past or end<=start)';
  END IF;
  IF v_veh_vtype <> v_slot_vtype THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Vehicle type does not fit this slot';
  END IF;

  SELECT status INTO v_user_status FROM app_user WHERE user_id = p_user_id;
  IF v_user_status <> 'ACTIVE' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'User account is suspended';
  END IF;

  SELECT COUNT(*) INTO v_cnt FROM reservation
   WHERE vehicle_id = p_vehicle_id AND status = 'CONFIRMED'
     AND start_time < p_end AND end_time > p_start;
  IF v_cnt > 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Vehicle already has an overlapping reservation';
  END IF;

  IF fn_is_slot_free(p_slot_id, p_start, p_end, NULL) = 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Slot already booked for an overlapping interval';
  END IF;

  INSERT INTO reservation(vehicle_id, slot_id, start_time, end_time)
  VALUES (p_vehicle_id, p_slot_id, p_start, p_end);
  SET p_res_id = LAST_INSERT_ID();

  COMMIT;
  SET p_msg = 'SUCCESS: reservation confirmed';
END$$

CREATE PROCEDURE sp_allocate_slot(
  IN  p_user_id INT, IN p_vehicle_id INT, IN p_zone_id INT,
  IN  p_start DATETIME, IN p_end DATETIME, IN p_demo_delay INT,
  OUT p_res_id INT, OUT p_slot_id INT, OUT p_msg VARCHAR(200))
BEGIN
  DECLARE v_owner     INT;
  DECLARE v_veh_vtype INT;
  DECLARE v_slot      INT;
  DECLARE v_cnt       INT DEFAULT 0;
  DECLARE v_err       VARCHAR(200);

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_err = MESSAGE_TEXT;
    ROLLBACK;
    SET p_res_id = NULL; SET p_slot_id = NULL;
    SET p_msg = CONCAT('FAILED: ', v_err);
  END;

  SET p_res_id = NULL; SET p_slot_id = NULL;
  SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
  START TRANSACTION;

  SELECT owner_id, vtype_id INTO v_owner, v_veh_vtype
    FROM vehicle WHERE vehicle_id = p_vehicle_id FOR UPDATE;           -- lock vehicle first
  IF v_owner IS NULL OR v_owner <> p_user_id THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Vehicle does not belong to this user';
  END IF;
  IF p_start < NOW() OR p_end <= p_start THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Invalid time window (past or end<=start)';
  END IF;

  SELECT COUNT(*) INTO v_cnt FROM reservation                           -- the check that was missing
   WHERE vehicle_id = p_vehicle_id AND status = 'CONFIRMED'
     AND start_time < p_end AND end_time > p_start;
  IF v_cnt > 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Vehicle already has an overlapping reservation';
  END IF;

  SELECT s.slot_id INTO v_slot
    FROM parking_slot s
   WHERE s.zone_id = p_zone_id AND s.status = 'ACTIVE' AND s.vtype_id = v_veh_vtype
     AND fn_is_slot_free(s.slot_id, p_start, p_end, NULL) = 1
   ORDER BY s.slot_id
   LIMIT 1
   FOR UPDATE SKIP LOCKED;
  IF v_slot IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'No free slot in this zone for the requested interval';
  END IF;
  IF p_demo_delay > 0 THEN DO SLEEP(p_demo_delay); END IF;

  INSERT INTO reservation(vehicle_id, slot_id, start_time, end_time)
  VALUES (p_vehicle_id, v_slot, p_start, p_end);
  SET p_res_id  = LAST_INSERT_ID();
  SET p_slot_id = v_slot;

  COMMIT;
  SET p_msg = 'SUCCESS: slot allocated';
END$$

DELIMITER ;

-- ---------------------------------------------------------------------
-- Clean up the duplicate rows already created by the bug (keeps 154, cancels 155 and 156).
-- Only needed on the Railway database; harmless elsewhere.
UPDATE reservation SET status = 'CANCELLED', cancelled_at = NOW() WHERE res_id IN (155, 156) AND status = 'CONFIRMED';

-- INV5: no vehicle may hold two overlapping CONFIRMED reservations (must be 0)
SELECT COUNT(*) AS INV5_vehicle_overlaps
  FROM reservation a JOIN reservation b
    ON a.vehicle_id = b.vehicle_id AND a.res_id < b.res_id
   AND a.status = 'CONFIRMED' AND b.status = 'CONFIRMED'
   AND a.start_time < b.end_time AND a.end_time > b.start_time;
